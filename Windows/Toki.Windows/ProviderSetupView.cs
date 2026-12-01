using System.ComponentModel;
using System.Diagnostics;
using Toki.Core;

namespace Toki.Windows;

internal static class ProviderSetupView {
    internal static (Label Instructions, LinkLabel Guide) Create(ProviderSetup setup) {
        var (instructions, guideText, url) = setup switch {
            ProviderSetup.ClaudeCode => (
                "Install Claude Code or sign in to your existing installation, then refresh.",
                "Claude Code setup guide", "https://code.claude.com/docs/en/setup#install-on-native-windows"),
            ProviderSetup.CodexInstall => (
                "Install the Codex CLI and sign in, then refresh Toki.",
                "Codex CLI setup guide", "https://developers.openai.com/codex/cli"),
            ProviderSetup.CodexSignIn => (
                "Open Codex and sign in, then refresh.",
                "Codex CLI sign-in guide", "https://developers.openai.com/codex/cli"),
            _ => throw new ArgumentOutOfRangeException(nameof(setup))
        };
        var message = Theme.CreateLabel(instructions, 9, Theme.MutedText);
        message.AutoSize = false;
        message.Dock = DockStyle.Fill;
        message.UseMnemonic = false;
        var link = new LinkLabel {
            AutoSize = true,
            Anchor = AnchorStyles.Left,
            LinkColor = Theme.Sage,
            ActiveLinkColor = Theme.Text,
            VisitedLinkColor = Theme.Sage,
            Text = guideText
        };
        link.LinkClicked += (_, _) => {
            try {
                Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            } catch (Win32Exception) {
                MessageBox.Show(link.FindForm(), url, guideText, MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
        };
        return (message, link);
    }
}
