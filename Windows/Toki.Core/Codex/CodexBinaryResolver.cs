using System.Runtime.InteropServices;

namespace Toki.Core.Codex;

internal sealed record CodexLaunch(
    string ExecutablePath,
    IReadOnlyList<string> Arguments,
    string Source,
    IReadOnlyDictionary<string, string>? Environment = null);

internal static class CodexBinaryResolver {
    internal const string NotFoundMessage =
        "The Codex CLI isn't installed where Toki can find it. Install the CLI and sign in, or choose the CLI location in Toki Settings. The .codex folder stores account data.";

    internal static CodexLaunch Resolve(
        AppSettings settings,
        IReadOnlyDictionary<string, string?> environment,
        string homeDirectory,
        Architecture? architecture = null) {
        var platform = architecture ?? RuntimeInformation.OSArchitecture;
        var explicitPath = PathHelpers.Clean(settings.CodexExecutable);
        if (explicitPath is not null) {
            return ResolveExplicit(explicitPath, environment, homeDirectory, platform);
        }
        foreach (var directory in SearchDirectories(environment)) {
            var candidate = Path.Combine(directory, "codex.exe");
            if (IsRegularFile(candidate)) {
                return new CodexLaunch(candidate, Array.Empty<string>(), "PATH " + candidate);
            }
        }
        foreach (var directory in StandaloneDirectories(settings, environment, homeDirectory)) {
            if (FindExecutableIn(directory) is { } executable) {
                return new CodexLaunch(executable, [], "standalone " + executable);
            }
        }
        foreach (var packageDirectory in NpmPackageDirectories(environment, homeDirectory)) {
            if (ResolveNpmPackage(packageDirectory, environment, platform, "npm") is { } launch) {
                return launch;
            }
        }
        throw new ProviderException(NotFoundMessage, ProviderSetup.CodexInstall);
    }

    internal static string CodexHome(AppSettings settings, IReadOnlyDictionary<string, string?> environment, string homeDirectory) {
        var explicitHome = PathHelpers.Clean(settings.CodexHome);
        if (explicitHome is not null) {
            return RequireAbsoluteDirectory(explicitHome, homeDirectory, "The Codex home set in Toki settings");
        }
        var environmentHome = PathHelpers.Clean(environment.GetValueOrDefault("CODEX_HOME"));
        if (environmentHome is not null) {
            return RequireAbsoluteDirectory(environmentHome, homeDirectory, "CODEX_HOME");
        }
        return Path.Combine(homeDirectory, ".codex");
    }

    internal static IReadOnlyList<string> SearchDirectories(IReadOnlyDictionary<string, string?> environment) {
        var path = environment.GetValueOrDefault("PATH");
        if (string.IsNullOrWhiteSpace(path)) {
            return Array.Empty<string>();
        }
        var directories = new List<string>();
        foreach (var entry in path.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)) {
            var directory = entry.Trim().Trim('"');
            if (!Path.IsPathFullyQualified(directory) || PathHelpers.HasControlCharacters(directory)) {
                continue;
            }
            if (!directories.Contains(directory, StringComparer.OrdinalIgnoreCase)) {
                directories.Add(directory);
            }
        }
        return directories;
    }

    internal static IReadOnlyList<string> NpmPackageDirectories(IReadOnlyDictionary<string, string?> environment, string homeDirectory) {
        var directories = new List<string>();
        void Add(string? root) {
            if (root is null) {
                return;
            }
            var directory = NpmPackageAt(root);
            if (!directories.Contains(directory, StringComparer.OrdinalIgnoreCase)) {
                directories.Add(directory);
            }
        }
        var appData = PathHelpers.Clean(environment.GetValueOrDefault("APPDATA"));
        if (appData is not null) {
            Add(Path.Combine(appData, "npm"));
        }
        foreach (var directory in SearchDirectories(environment)) {
            Add(directory);
        }
        Add(PathHelpers.Clean(environment.GetValueOrDefault("npm_config_prefix")));
        Add(Path.Combine(homeDirectory, "AppData", "Roaming", "npm"));
        Add(PathHelpers.Clean(environment.GetValueOrDefault("ProgramFiles")) is { } programFiles
            ? Path.Combine(programFiles, "nodejs")
            : null);
        return directories;
    }

    internal static string? FindNode(IReadOnlyDictionary<string, string?> environment) {
        foreach (var directory in SearchDirectories(environment)) {
            foreach (var name in new[] { "node.exe", "node" }) {
                var candidate = Path.Combine(directory, name);
                if (IsRegularFile(candidate)) {
                    return candidate;
                }
            }
        }
        foreach (var root in new[] {
                     PathHelpers.Clean(environment.GetValueOrDefault("ProgramFiles")),
                     PathHelpers.Clean(environment.GetValueOrDefault("ProgramFiles(x86)"))
                 }) {
            if (root is null) {
                continue;
            }
            var candidate = Path.Combine(root, "nodejs", "node.exe");
            if (IsRegularFile(candidate)) {
                return candidate;
            }
        }
        return null;
    }

    internal static bool IsRegularFile(string path) {
        try {
            if (!File.Exists(path)) {
                return false;
            }
            return (File.GetAttributes(path) & FileAttributes.Directory) == 0;
        } catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException) {
            return false;
        }
    }

    internal static CodexLaunch ResolveExplicit(string rawPath, IReadOnlyDictionary<string, string?> environment,
        string homeDirectory, Architecture? architecture = null) {
        var path = PathHelpers.ExpandPath(rawPath, homeDirectory);
        if (!Path.IsPathFullyQualified(path) || PathHelpers.HasControlCharacters(path)) {
            throw new ProviderException("The Codex CLI location must be an absolute Windows path.");
        }
        var platform = architecture ?? RuntimeInformation.OSArchitecture;
        if (Path.GetFileName(Path.TrimEndingDirectorySeparator(path)).Equals(".codex", StringComparison.OrdinalIgnoreCase)) {
            throw new ProviderException("Use the .codex folder in Codex data folder. Leave CLI location blank for automatic discovery or choose codex.exe.");
        }
        if (Directory.Exists(path)) {
            var executable = FindExecutableIn(path);
            if (executable is not null) {
                return new CodexLaunch(executable, [], "settings " + executable);
            }
            var package = Path.GetFileName(Path.TrimEndingDirectorySeparator(path)).Equals("codex", StringComparison.OrdinalIgnoreCase)
                && string.Equals(Path.GetFileName(Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(path))), "@openai", StringComparison.OrdinalIgnoreCase)
                ? path : NpmPackageAt(path);
            return ResolveNpmPackage(package, environment, platform, "settings")
                ?? throw new ProviderException("No Codex CLI was found in that folder. Choose the folder containing codex.exe or the CLI file itself.");
        }
        if (!IsRegularFile(path)) {
            throw new ProviderException("The Codex CLI location set in Toki settings was not found: " + path);
        }
        var extension = Path.GetExtension(path);
        if (extension.Equals(".cmd", StringComparison.OrdinalIgnoreCase) || extension.Equals(".ps1", StringComparison.OrdinalIgnoreCase)) {
            if (Path.GetFileNameWithoutExtension(path).Equals("codex", StringComparison.OrdinalIgnoreCase)
                && ResolveNpmPackage(NpmPackageAt(Path.GetDirectoryName(path)!), environment, platform, "settings") is { } launch) {
                return launch;
            }
            throw new ProviderException("Toki could not find the Codex npm package next to this launcher. Choose codex.exe or codex.js.");
        }
        if (extension.Equals(".js", StringComparison.OrdinalIgnoreCase)
            || extension.Equals(".mjs", StringComparison.OrdinalIgnoreCase)
            || extension.Equals(".cjs", StringComparison.OrdinalIgnoreCase)) {
            var directory = Path.GetDirectoryName(path)!;
            if (Path.GetFileName(path).Equals("codex.js", StringComparison.OrdinalIgnoreCase)
                && Path.GetFileName(directory).Equals("bin", StringComparison.OrdinalIgnoreCase)) {
                var packageDirectory = Path.GetDirectoryName(directory);
                if (packageDirectory is not null
                    && Path.GetFileName(packageDirectory).Equals("codex", StringComparison.OrdinalIgnoreCase)
                    && string.Equals(Path.GetFileName(Path.GetDirectoryName(packageDirectory)), "@openai", StringComparison.OrdinalIgnoreCase)
                    && ResolveNpmPackage(packageDirectory, environment, platform, "settings") is { } launch) {
                    return launch;
                }
            }
            var node = FindNode(environment);
            if (node is null) {
                throw new ProviderException("This Codex CLI requires Node.js. Install Node.js or choose a native codex.exe.");
            }
            return new CodexLaunch(node, [path], "settings " + path);
        }
        if (!extension.Equals(".exe", StringComparison.OrdinalIgnoreCase)) {
            throw new ProviderException("Choose the Codex CLI file (.exe or npm launcher) or its installation folder.");
        }
        return new CodexLaunch(path, [], "settings " + path);
    }

    private static string NpmPackageAt(string prefix) => Path.Combine(prefix, "node_modules", "@openai", "codex");

    private static string? FindExecutableIn(string directory) {
        var executable = Path.Combine(directory, "codex.exe");
        if (IsRegularFile(executable)) {
            return executable;
        }
        executable = Path.Combine(directory, "bin", "codex.exe");
        return IsRegularFile(executable) ? executable : null;
    }

    private static IEnumerable<string> StandaloneDirectories(AppSettings settings,
        IReadOnlyDictionary<string, string?> environment, string homeDirectory) {
        if (PathHelpers.Clean(environment.GetValueOrDefault("CODEX_INSTALL_DIR")) is { } custom
            && Path.IsPathFullyQualified(custom) && !PathHelpers.HasControlCharacters(custom)) {
            yield return custom;
        }
        var localAppData = PathHelpers.Clean(environment.GetValueOrDefault("LOCALAPPDATA"))
            ?? Path.Combine(homeDirectory, "AppData", "Local");
        if (Path.IsPathFullyQualified(localAppData) && !PathHelpers.HasControlCharacters(localAppData)) {
            yield return Path.Combine(localAppData, "Programs", "OpenAI", "Codex", "bin");
            yield return Path.Combine(localAppData, "Microsoft", "WinGet", "Links");
        }
        yield return Path.Combine(CodexHome(settings, environment, homeDirectory), "packages", "standalone", "current");
    }

    private static CodexLaunch? ResolveNpmPackage(string packageDirectory,
        IReadOnlyDictionary<string, string?> environment, Architecture platform, string source) {
        var executable = FindNativeVendorBinary(packageDirectory, platform);
        if (executable is not null) {
            return new CodexLaunch(executable, [], source + " " + executable);
        }
        var entry = Path.Combine(packageDirectory, "bin", "codex.js");
        if (IsRegularFile(entry) && FindNode(environment) is { } node) {
            return new CodexLaunch(node, [entry], source + " " + entry);
        }
        return null;
    }

    private static string RequireAbsoluteDirectory(string rawDirectory, string homeDirectory, string label) {
        var directory = PathHelpers.ExpandPath(rawDirectory, homeDirectory);
        if (!Path.IsPathRooted(directory) || PathHelpers.HasControlCharacters(directory)) {
            throw new ProviderException(label + " must be an absolute path.");
        }
        return directory;
    }

    private static string? FindNativeVendorBinary(string packageDirectory, Architecture platform) {
        var targets = platform == Architecture.Arm64
            ? new[] { ("arm64", "aarch64"), ("x64", "x86_64") }
            : new[] { ("x64", "x86_64") };
        var packageParent = Path.GetDirectoryName(packageDirectory);
        foreach (var (architecture, target) in targets) {
            var name = "codex-win32-" + architecture;
            var nested = Path.Combine(packageDirectory, "node_modules", "@openai", name);
            var sibling = packageParent is null ? nested : Path.Combine(packageParent, name);
            foreach (var root in new[] { nested, sibling, packageDirectory }) {
                var vendor = Path.Combine(root, "vendor", target + "-pc-windows-msvc");
                var executable = FindExecutableIn(vendor) ?? FindExecutableIn(Path.Combine(vendor, "codex"));
                if (executable is not null) {
                    return executable;
                }
                if (root != packageDirectory && FindExecutableIn(root) is { } packageExecutable) {
                    return packageExecutable;
                }
            }
        }
        return FindExecutableIn(packageDirectory);
    }
}
