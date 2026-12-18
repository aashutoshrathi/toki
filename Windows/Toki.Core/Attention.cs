using System.Text;
using System.Text.Json;

namespace Toki.Core;

/// <summary>One question an agent is blocked on, with the options it offers.</summary>
public sealed record AttentionQuestion(string Question, string Header, bool Multi, IReadOnlyList<string> Options);

/// <summary>What an agent is waiting for: a permission prompt or a question.</summary>
public sealed record AgentAttention(string Kind, string Prompt, string? Detail, IReadOnlyList<AttentionQuestion> Questions) {
    public bool IsQuestion => Kind == "question";

    /// <summary>The one-line text a notification or an Events row shows.</summary>
    public string Summary {
        get {
            var text = string.IsNullOrWhiteSpace(Detail) ? Prompt : Prompt + " " + Detail;
            return text.Length > 240 ? text[..237] + "..." : text;
        }
    }
}

/// <summary>
/// Reads a transcript's tail to decide whether its agent is parked on a permission prompt or a
/// question. This mirrors the shared companion server's <c>claude_attention</c> and
/// <c>codex_attention</c> so the phone and the desktop agree on what "waiting" means.
/// </summary>
public static class AttentionReader {
    /// <summary>A session has to sit quiet this long before it counts as blocked rather than busy.</summary>
    public static readonly TimeSpan QuietPeriod = TimeSpan.FromSeconds(10);

    /// <summary>Only the tail matters: a pending call is the last unresolved one, so nothing follows it.</summary>
    private const int TailBytes = 512 * 1024;

    private static readonly HashSet<string> AutoAcceptedEdits = new(StringComparer.Ordinal) {
        "Edit", "Write", "MultiEdit", "NotebookEdit"
    };

    /// <summary>Returns what the agent at <paramref name="path"/> is waiting for, or null.</summary>
    public static AgentAttention? Read(string provider, string path, DateTimeOffset now) {
        if (!IsQuiet(path, now)) {
            return null;
        }
        return provider switch {
            "claude" => Claude(path),
            "codex" => Codex(path),
            _ => null
        };
    }

    internal static bool IsQuiet(string path, DateTimeOffset now) {
        try {
            var info = new FileInfo(path);
            if (!info.Exists || info.Length == 0) {
                return false;
            }
            return now - info.LastWriteTimeUtc >= QuietPeriod;
        } catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) {
            return false;
        }
    }

    internal static AgentAttention? Claude(string path) {
        var pending = new Dictionary<string, PendingCall>(StringComparer.Ordinal);
        var order = new List<string>();
        string? mode = null;
        foreach (var line in ReadLines(path)) {
            using var document = Parse(line);
            if (document is null) {
                continue;
            }
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) {
                continue;
            }
            if (JsonHelpers.TryGetString(root, "permissionMode") is { } permissionMode) {
                mode = permissionMode;
            }
            var type = JsonHelpers.TryGetString(root, "type");
            if (type is not ("user" or "assistant")) {
                continue;
            }
            if (!root.TryGetProperty("message", out var message) || message.ValueKind != JsonValueKind.Object) {
                continue;
            }
            if (!message.TryGetProperty("content", out var content) || content.ValueKind != JsonValueKind.Array) {
                continue;
            }
            foreach (var block in content.EnumerateArray()) {
                if (block.ValueKind != JsonValueKind.Object) {
                    continue;
                }
                var blockType = JsonHelpers.TryGetString(block, "type");
                if (type == "user" && blockType == "tool_result") {
                    if (JsonHelpers.TryGetString(block, "tool_use_id") is { } resolved) {
                        pending.Remove(resolved);
                    }
                } else if (type == "assistant" && blockType == "tool_use") {
                    if (JsonHelpers.TryGetString(block, "id") is not { } id) {
                        continue;
                    }
                    var name = JsonHelpers.TryGetString(block, "name") ?? "?";
                    var input = block.TryGetProperty("input", out var raw) && raw.ValueKind == JsonValueKind.Object ? raw : default;
                    pending[id] = new PendingCall(name, ToolSummary(input), Questions(name, input));
                    order.Add(id);
                }
            }
        }

        var last = LastPending(pending, order);
        if (last is null) {
            return null;
        }
        if (last.Name == "AskUserQuestion") {
            return QuestionAttention(last.Questions);
        }
        if (last.Name is "ExitPlanMode" or "EnterPlanMode") {
            return new AgentAttention("question", "Waiting on plan approval", null, Array.Empty<AttentionQuestion>());
        }
        if (mode is "auto" or "bypassPermissions") {
            return null;
        }
        if (mode == "acceptEdits" && AutoAcceptedEdits.Contains(last.Name)) {
            return null;
        }
        return new AgentAttention("permission", $"Allow {last.Name}?", last.Detail, Array.Empty<AttentionQuestion>());
    }

    internal static AgentAttention? Codex(string path) {
        var pending = new Dictionary<string, PendingCall>(StringComparer.Ordinal);
        var order = new List<string>();
        string? policy = null;
        foreach (var line in ReadLines(path)) {
            using var document = Parse(line);
            if (document is null) {
                continue;
            }
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) {
                continue;
            }
            var type = JsonHelpers.TryGetString(root, "type");
            if (!root.TryGetProperty("payload", out var payload) || payload.ValueKind != JsonValueKind.Object) {
                continue;
            }
            if (type == "turn_context") {
                if (JsonHelpers.TryGetString(payload, "approval_policy") is { } approvalPolicy) {
                    policy = approvalPolicy;
                }
                continue;
            }
            if (type != "response_item") {
                continue;
            }
            var itemType = JsonHelpers.TryGetString(payload, "type");
            if (itemType is "function_call" or "local_shell_call" or "custom_tool_call") {
                var name = JsonHelpers.TryGetString(payload, "name") ?? itemType;
                // `wait` polls a running unified-exec cell, so an unresolved wait is still running.
                if (name == "wait") {
                    continue;
                }
                if ((JsonHelpers.TryGetString(payload, "call_id") ?? JsonHelpers.TryGetString(payload, "id")) is not { } id) {
                    continue;
                }
                var questions = name == "request_user_input" ? SarvamQuestions(payload) : Array.Empty<AttentionQuestion>();
                var summary = questions.Count > 0 ? questions[0].Question : CallSummary(payload);
                pending[id] = new PendingCall(name, summary, questions);
                order.Add(id);
            } else if (itemType is "function_call_output" or "custom_tool_call_output") {
                if (JsonHelpers.TryGetString(payload, "call_id") is { } resolved) {
                    pending.Remove(resolved);
                }
            }
        }

        var last = LastPending(pending, order);
        if (last is null) {
            return null;
        }
        // A question is not an approval: the policy only auto-answers approvals.
        if (last.Questions.Count > 0) {
            return QuestionAttention(last.Questions);
        }
        if (policy == "never") {
            return null;
        }
        var label = string.IsNullOrWhiteSpace(last.Detail) ? last.Name : last.Detail;
        return new AgentAttention("permission", $"Approve: {label}?", null, Array.Empty<AttentionQuestion>());
    }

    private static PendingCall? LastPending(Dictionary<string, PendingCall> pending, List<string> order) {
        for (var index = order.Count - 1; index >= 0; index--) {
            if (pending.TryGetValue(order[index], out var call)) {
                return call;
            }
        }
        return null;
    }

    private static AgentAttention QuestionAttention(IReadOnlyList<AttentionQuestion> questions) {
        var prompt = questions.Count > 0 && questions[0].Question.Length > 0
            ? questions[0].Question
            : "Agent is waiting on you";
        return new AgentAttention("question", prompt, null, questions);
    }

    private static IReadOnlyList<AttentionQuestion> Questions(string name, JsonElement input) =>
        name == "AskUserQuestion" ? NormalizeQuestions(input, "multiSelect") : Array.Empty<AttentionQuestion>();

    private static IReadOnlyList<AttentionQuestion> SarvamQuestions(JsonElement payload) {
        if (JsonHelpers.TryGetString(payload, "arguments") is not { } arguments) {
            return Array.Empty<AttentionQuestion>();
        }
        using var document = Parse(arguments);
        return document is not null && document.RootElement.ValueKind == JsonValueKind.Object
            ? NormalizeQuestions(document.RootElement, "multiSelect")
            : Array.Empty<AttentionQuestion>();
    }

    private static IReadOnlyList<AttentionQuestion> NormalizeQuestions(JsonElement input, string multiKey) {
        if (input.ValueKind != JsonValueKind.Object
            || !input.TryGetProperty("questions", out var questions)
            || questions.ValueKind != JsonValueKind.Array) {
            return Array.Empty<AttentionQuestion>();
        }
        var result = new List<AttentionQuestion>();
        foreach (var question in questions.EnumerateArray()) {
            if (question.ValueKind != JsonValueKind.Object) {
                continue;
            }
            var options = new List<string>();
            if (question.TryGetProperty("options", out var rawOptions) && rawOptions.ValueKind == JsonValueKind.Array) {
                foreach (var option in rawOptions.EnumerateArray()) {
                    if (option.ValueKind == JsonValueKind.Object && JsonHelpers.TryGetString(option, "label") is { } label) {
                        options.Add(label);
                    } else if (option.ValueKind == JsonValueKind.String && option.GetString() is { Length: > 0 } text) {
                        options.Add(text);
                    }
                }
            }
            var multi = question.TryGetProperty(multiKey, out var flag) && flag.ValueKind == JsonValueKind.True;
            result.Add(new AttentionQuestion(
                JsonHelpers.TryGetString(question, "question") ?? "",
                JsonHelpers.TryGetString(question, "header") ?? "",
                multi,
                options));
        }
        return result;
    }

    private static string? ToolSummary(JsonElement input) {
        if (input.ValueKind != JsonValueKind.Object) {
            return null;
        }
        foreach (var key in new[] { "description", "command", "file_path", "pattern", "prompt", "url" }) {
            if (JsonHelpers.TryGetString(input, key) is not { } value) {
                continue;
            }
            var first = value.Split('\n')[0].Trim();
            if (first.Length > 0) {
                return Clip(first);
            }
        }
        return null;
    }

    private static string? CallSummary(JsonElement payload) {
        if (payload.TryGetProperty("action", out var action) && action.ValueKind == JsonValueKind.Object
            && action.TryGetProperty("command", out var actionCommand)) {
            if (actionCommand.ValueKind == JsonValueKind.Array) {
                return Clip(string.Join(" ", actionCommand.EnumerateArray().Select(Text)));
            }
            if (actionCommand.ValueKind == JsonValueKind.String) {
                return Clip(actionCommand.GetString());
            }
        }
        if (JsonHelpers.TryGetString(payload, "arguments") is { } arguments) {
            using var document = Parse(arguments);
            if (document is not null && document.RootElement.ValueKind == JsonValueKind.Object) {
                var root = document.RootElement;
                if (root.TryGetProperty("command", out var command)) {
                    if (command.ValueKind == JsonValueKind.Array) {
                        return Clip(string.Join(" ", command.EnumerateArray().Select(Text)));
                    }
                    if (command.ValueKind == JsonValueKind.String) {
                        return Clip(command.GetString());
                    }
                }
                var pairs = string.Join(" ", root.EnumerateObject()
                    .Where(property => property.Value.ValueKind is JsonValueKind.String or JsonValueKind.Number)
                    .Select(property => property.Name + "=" + Text(property.Value)));
                if (pairs.Length > 0) {
                    return Clip(pairs);
                }
            }
            return Clip(arguments);
        }
        // Unified-exec calls carry the command text in `input`, not `arguments`.
        if (JsonHelpers.TryGetString(payload, "input") is { } input) {
            return Clip(string.Join(" ", input.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)));
        }
        return null;
    }

    private static string Text(JsonElement value) => value.ValueKind == JsonValueKind.String ? value.GetString() ?? "" : value.ToString();

    private static string? Clip(string? text) {
        if (string.IsNullOrWhiteSpace(text)) {
            return null;
        }
        var trimmed = text.Trim();
        return trimmed.Length > 160 ? trimmed[..160] : trimmed;
    }

    private static JsonDocument? Parse(string line) {
        if (string.IsNullOrWhiteSpace(line)) {
            return null;
        }
        try {
            return JsonDocument.Parse(line);
        } catch (JsonException) {
            return null;
        }
    }

    private static IEnumerable<string> ReadLines(string path) {
        byte[] buffer;
        long start;
        try {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            start = Math.Max(0, stream.Length - TailBytes);
            stream.Seek(start, SeekOrigin.Begin);
            buffer = new byte[stream.Length - start];
            var read = stream.ReadAtLeast(buffer, buffer.Length, throwOnEndOfStream: false);
            if (read < buffer.Length) {
                Array.Resize(ref buffer, read);
            }
        } catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) {
            return Array.Empty<string>();
        }
        var lines = Encoding.UTF8.GetString(buffer).Split('\n');
        // A tail read starts mid-record, so the first line is a fragment.
        return start > 0 ? lines.Skip(1) : lines;
    }

    private sealed record PendingCall(string Name, string? Detail, IReadOnlyList<AttentionQuestion> Questions);
}
