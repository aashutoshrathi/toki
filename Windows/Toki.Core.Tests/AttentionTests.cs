namespace Toki.Core.Tests;

internal static class AttentionTests {
    internal static void Run() {
        TestHarness.Run("attention reports a pending Claude tool as a permission prompt", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "claude.jsonl",
                """{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"npm test"}}]}}""");
            var attention = AttentionReader.Read("claude", path, Quiet());
            TestHarness.True(attention is not null, "a pending tool must be reported");
            TestHarness.Equal("permission", attention!.Kind);
            TestHarness.Equal("Allow Bash?", attention.Prompt);
            TestHarness.Equal("npm test", attention.Detail);
        });

        TestHarness.Run("attention ignores a resolved Claude tool", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "claude.jsonl",
                """{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"npm test"}}]}}""",
                """{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1"}]}}""");
            TestHarness.True(AttentionReader.Read("claude", path, Quiet()) is null, "a resolved tool is not waiting");
        });

        TestHarness.Run("attention reports the last pending Claude tool", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "claude.jsonl",
                """{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"a.cs"}}]}}""",
                """{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t2","name":"Write","input":{"file_path":"b.cs"}}]}}""",
                """{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t2"}]}}""");
            var attention = AttentionReader.Read("claude", path, Quiet());
            TestHarness.Equal("Allow Read?", attention!.Prompt);
        });

        TestHarness.Run("attention carries Claude question options", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "claude.jsonl",
                """{"type":"assistant","message":{"content":[{"type":"tool_use","id":"q1","name":"AskUserQuestion","input":{"questions":[{"question":"Which database?","header":"Storage","multiSelect":true,"options":[{"label":"Postgres"},{"label":"SQLite"}]}]}}]}}""");
            var attention = AttentionReader.Read("claude", path, Quiet());
            TestHarness.True(attention!.IsQuestion, "AskUserQuestion must be a question");
            TestHarness.Equal("Which database?", attention.Prompt);
            TestHarness.Equal(1, attention.Questions.Count);
            TestHarness.True(attention.Questions[0].Multi, "multiSelect must be carried");
            TestHarness.Equal("Postgres", attention.Questions[0].Options[0]);
            TestHarness.Equal("SQLite", attention.Questions[0].Options[1]);
        });

        TestHarness.Run("attention respects Claude permission modes", () => {
            using var temp = new TempDirectory();
            var auto = Write(temp, "auto.jsonl",
                """{"type":"assistant","permissionMode":"auto","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}""");
            TestHarness.True(AttentionReader.Read("claude", auto, Quiet()) is null, "auto mode answers approvals itself");
            var edits = Write(temp, "edits.jsonl",
                """{"type":"assistant","permissionMode":"acceptEdits","message":{"content":[{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"a.cs"}}]}}""");
            TestHarness.True(AttentionReader.Read("claude", edits, Quiet()) is null, "acceptEdits auto-accepts edits");
            var bash = Write(temp, "bash.jsonl",
                """{"type":"assistant","permissionMode":"acceptEdits","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}""");
            TestHarness.True(AttentionReader.Read("claude", bash, Quiet()) is not null, "acceptEdits still asks for Bash");
        });

        TestHarness.Run("attention waits for the quiet period", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "claude.jsonl",
                """{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}""");
            TestHarness.True(AttentionReader.Read("claude", path, DateTimeOffset.UtcNow) is null, "a busy session is not waiting");
            TestHarness.True(AttentionReader.Read("claude", path, Quiet()) is not null, "a quiet session is waiting");
        });

        TestHarness.Run("attention reports a pending Codex call", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "codex.jsonl",
                """{"type":"turn_context","payload":{"approval_policy":"on-request"}}""",
                """{"type":"response_item","payload":{"type":"function_call","name":"shell","call_id":"c1","arguments":"{\"command\":[\"npm\",\"test\"]}"}}""");
            var attention = AttentionReader.Read("codex", path, Quiet());
            TestHarness.Equal("permission", attention!.Kind);
            TestHarness.Equal("Approve: npm test?", attention.Prompt);
        });

        TestHarness.Run("attention reads a Codex local shell command", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "codex.jsonl",
                """{"type":"response_item","payload":{"type":"local_shell_call","call_id":"c1","action":{"command":["git","status"]}}}""");
            var attention = AttentionReader.Read("codex", path, Quiet());
            TestHarness.Equal("Approve: git status?", attention!.Prompt);
        });

        TestHarness.Run("attention ignores a resolved Codex call", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "codex.jsonl",
                """{"type":"response_item","payload":{"type":"function_call","name":"shell","call_id":"c1","arguments":"{\"command\":\"ls\"}"}}""",
                """{"type":"response_item","payload":{"type":"function_call_output","call_id":"c1"}}""");
            TestHarness.True(AttentionReader.Read("codex", path, Quiet()) is null, "a resolved call is not waiting");
        });

        TestHarness.Run("attention ignores Codex approvals under never", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "codex.jsonl",
                """{"type":"turn_context","payload":{"approval_policy":"never"}}""",
                """{"type":"response_item","payload":{"type":"function_call","name":"shell","call_id":"c1","arguments":"{\"command\":\"ls\"}"}}""");
            TestHarness.True(AttentionReader.Read("codex", path, Quiet()) is null, "never policy auto-answers approvals");
        });

        TestHarness.Run("attention ignores a running Codex wait", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "codex.jsonl",
                """{"type":"response_item","payload":{"type":"function_call","name":"wait","call_id":"c1","arguments":"{}"}}""");
            TestHarness.True(AttentionReader.Read("codex", path, Quiet()) is null, "an unresolved wait is still running");
        });

        TestHarness.Run("attention carries Codex request_user_input questions", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "codex.jsonl",
                """{"type":"turn_context","payload":{"approval_policy":"never"}}""",
                """{"type":"response_item","payload":{"type":"function_call","name":"request_user_input","call_id":"c1","arguments":"{\"questions\":[{\"question\":\"Pick a target\",\"options\":[{\"label\":\"Staging\"}]}]}"}}""");
            var attention = AttentionReader.Read("codex", path, Quiet());
            TestHarness.True(attention!.IsQuestion, "request_user_input must be a question");
            TestHarness.Equal("Pick a target", attention.Prompt);
            TestHarness.Equal("Staging", attention.Questions[0].Options[0]);
        });

        TestHarness.Run("attention tolerates malformed transcript lines", () => {
            using var temp = new TempDirectory();
            var path = Write(temp, "claude.jsonl",
                "not json",
                """{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}""",
                "{\"type\":\"assistant\",\"message\":");
            TestHarness.True(AttentionReader.Read("claude", path, Quiet()) is not null, "a bad line must not hide a pending call");
        });

        TestHarness.Run("attention tracker notifies once per episode", () => {
            var tracker = new AgentAttentionTracker();
            var first = Agent("a", "Bash");
            TestHarness.Equal(0, tracker.NewlyWaiting([first]).Count, "the first scan only seeds");
            TestHarness.Equal(0, tracker.NewlyWaiting([first]).Count, "a continuing episode must not repeat");
            TestHarness.Equal(0, tracker.NewlyWaiting([]).Count, "an agent that stops waiting leaves the set");
            TestHarness.Equal(1, tracker.NewlyWaiting([first]).Count, "a returning agent is a new episode");
        });

        TestHarness.Run("attention tracker reports a second agent in the same scan", () => {
            var tracker = new AgentAttentionTracker();
            tracker.NewlyWaiting([Agent("a", "Bash")]);
            var fresh = tracker.NewlyWaiting([Agent("a", "Bash"), Agent("b", "Write")]);
            TestHarness.Equal(1, fresh.Count);
            TestHarness.Equal("b", fresh[0].Identity);
        });

        TestHarness.Run("attention tracker deduplicates one identity", () => {
            var tracker = new AgentAttentionTracker();
            tracker.NewlyWaiting([]);
            var fresh = tracker.NewlyWaiting([Agent("a", "Bash"), Agent("a", "Bash")]);
            TestHarness.Equal(1, fresh.Count);
        });

        TestHarness.Run("attention tracker reseeds after reset", () => {
            var tracker = new AgentAttentionTracker();
            tracker.NewlyWaiting([Agent("a", "Bash")]);
            tracker.Reset();
            TestHarness.Equal(0, tracker.NewlyWaiting([Agent("a", "Bash")]).Count, "reset must seed again");
        });

        TestHarness.Run("session catalog reuses unchanged parses", () => {
            SessionCatalog.ClearCache();
            // The system temp root is a symlink on macOS, which the scanner rejects by design.
            var root = System.IO.Path.Combine(AppContext.BaseDirectory, "session-cache-" + Guid.NewGuid().ToString("N"));
            var projects = System.IO.Path.Combine(root, "projects");
            Directory.CreateDirectory(projects);
            try {
                var path = System.IO.Path.Combine(projects, "one.jsonl");
                File.WriteAllText(path, """{"type":"user","message":{"content":"First title"}}""");
                var missing = System.IO.Path.Combine(root, "missing");
                var first = SessionCatalog.ScanRoots(root, missing, CancellationToken.None);
                TestHarness.Equal("First title", first.Sessions[0].Title);
                var second = SessionCatalog.ScanRoots(root, missing, CancellationToken.None);
                TestHarness.Equal("First title", second.Sessions[0].Title);
                File.WriteAllText(path, """{"type":"user","message":{"content":"Second title"}}""");
                File.SetLastWriteTimeUtc(path, DateTime.UtcNow.AddMinutes(1));
                var third = SessionCatalog.ScanRoots(root, missing, CancellationToken.None);
                TestHarness.Equal("Second title", third.Sessions[0].Title);
            } finally {
                Directory.Delete(root, true);
            }
        });
    }

    private static DateTimeOffset Quiet() => DateTimeOffset.UtcNow.AddSeconds(30);

    private static WaitingAgent Agent(string identity, string tool) =>
        new(identity, "claude", "Conversation " + identity,
            new AgentAttention("permission", "Allow " + tool + "?", null, Array.Empty<AttentionQuestion>()));

    private static string Write(TempDirectory temp, string name, params string[] lines) {
        var path = System.IO.Path.Combine(temp.Path, name);
        File.WriteAllText(path, string.Join("\n", lines) + "\n");
        return path;
    }
}
