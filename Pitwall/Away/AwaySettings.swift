import SwiftUI
import AppKit

/// Settings → Away: connect Telegram and Slack, pair your account, and the
/// rules for when requests leave the Mac.
struct AwaySettings: View {
    @ObservedObject var prefs: Prefs
    @ObservedObject private var relay = AwayRelay.shared
    @ObservedObject private var miniApp = MiniApp.shared
    @State private var telegramToken = ""
    @State private var slackBot = ""
    @State private var slackApp = ""
    @State private var checking: String?
    @State private var showManifest = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Card {
                Row("Away now", relay.away ? relay.reason : "Requests stay on the Mac until you're away.", symbol: "antenna.radiowaves.left.and.right") {
                    Toggle("", isOn: $prefs.awayManual).labelsHidden().toggleStyle(.switch)
                }
                Divider()
                Row("Away after no input for", "Also when the screen locks.", symbol: "moon.zzz") {
                    Stepper("\(Int(prefs.awayIdleMinutes)) min", value: $prefs.awayIdleMinutes, in: 1...60)
                }
                Divider()
                Row("Send if unanswered for", "Even while you're at the Mac.", symbol: "clock") {
                    Stepper("\(Int(prefs.awayUnansweredMinutes)) min", value: $prefs.awayUnansweredMinutes, in: 1...60)
                }
                Divider()
                Row("“Finished” messages", "When a chat or wall agent finishes while you're away.", symbol: "checkmark.circle") {
                    Toggle("", isOn: $prefs.awayDoneNotices).labelsHidden().toggleStyle(.switch)
                }
            }
            telegramCard
            slackCard
            Text(prefs.miniApp
                 ? "The Mini App reaches Pitwall on this Mac through a Cloudflare quick tunnel, and every request must be signed by Telegram for your paired account. It shows your chats' messages, tool calls and terminal output, and can start chats and answer approvals. Approval messages expire after 30 minutes. Tokens are kept in the Keychain."
                 : "Pitwall only makes outbound connections; nothing on your Mac listens to the internet. Only your paired account can answer, each request expires after 30 minutes, and Always allow stays on the Mac. Commands are sent as typed; file contents, diffs and environment values are not. Tokens are kept in the Keychain. Workspaces and agents can turn relaying off in their loadout.")
                .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Telegram

    private var telegramCard: some View {
        let cfg = relay.config.telegram
        let hasToken = TelegramChannel.token != nil
        return Card {
            HStack(spacing: 10) {
                Image(systemName: "paperplane.fill").foregroundStyle(Color(red: 0.16, green: 0.6, blue: 0.86)).frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Telegram").font(.system(size: 13, weight: .semibold))
                    Text(telegramStatus(cfg, hasToken)).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                if hasToken {
                    Button("Disconnect") {
                        Secrets.set("telegram-bot", nil)
                        relay.unpair(relay.telegram)
                        relay.telegram.stop()
                    }
                    .buttonStyle(.action(.destructive))
                }
            }
            if !hasToken {
                Text("Create a bot with @BotFather in Telegram (/newbot), then paste its token here.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                HStack {
                    SecureField("Bot token", text: $telegramToken).textFieldStyle(.roundedBorder)
                    Button(checking == "telegram" ? "Checking…" : "Connect") { connectTelegram() }
                        .buttonStyle(.action(.primary)).disabled(telegramToken.isEmpty || checking != nil)
                }
            } else if cfg.ownerID == nil {
                pairingRow(relay.telegram, how: "Send this to @\(cfg.botName ?? "your bot") in Telegram:", command: "/start")
            } else {
                HStack {
                    Spacer()
                    Button("Send a test") { relay.telegram.send("Pitwall test: approvals and questions will arrive here while you're away.", buttons: []) { r in relay.lastNote["telegram"] = r == nil ? "Couldn't send" : "Sent" } }
                        .buttonStyle(.action(.secondary))
                    Button("Pair again") { relay.unpair(relay.telegram); relay.startPairing(relay.telegram) }.buttonStyle(.action(.secondary))
                }
                Divider()
                Row("Messages from agents", "Agents can send you messages and files here (at most \(PhoneSends.perHour) an hour each), even while you're at the Mac.", symbol: "paperplane") {
                    Toggle("", isOn: $prefs.agentPhone).labelsHidden().toggleStyle(.switch)
                }
                Divider()
                Row("Mini App", miniAppStatus, symbol: "iphone") {
                    Toggle("", isOn: $prefs.miniApp).labelsHidden().toggleStyle(.switch)
                }
            }
        }
    }

    private var miniAppStatus: String {
        switch miniApp.status {
        case .off:
            return MiniAppTunnel.binary == nil
                ? "Chats, agents and workspaces in Telegram. Needs cloudflared (brew install cloudflared)."
                : "Chats, agents and workspaces in Telegram, from the bot's menu button."
        case .starting: return "Starting the tunnel…"
        case .live(let u): return "Open it from the Pitwall button next to the message field · \(u.host ?? "")"
        case .failed(let e): return e
        }
    }

    private func telegramStatus(_ cfg: ChannelsConfig.Telegram, _ hasToken: Bool) -> String {
        if !hasToken { return "Not connected" }
        if cfg.ownerID == nil { return "@\(cfg.botName ?? "bot") · waiting to pair" }
        if let e = relay.telegram.lastError { return "@\(cfg.botName ?? "bot") · \(e)" }
        return "@\(cfg.botName ?? "bot") · paired" + (relay.lastNote["telegram"].map { " · \($0)" } ?? "")
    }

    private func connectTelegram() {
        Secrets.set("telegram-bot", telegramToken.trimmingCharacters(in: .whitespacesAndNewlines))
        checking = "telegram"
        relay.telegram.check { name in
            checking = nil
            guard let name else {
                Secrets.set("telegram-bot", nil)
                relay.lastNote["telegram"] = "That token didn't work"
                return
            }
            telegramToken = ""
            relay.update { $0.telegram.botName = name }
            relay.restart(relay.telegram)
            relay.startPairing(relay.telegram)
        }
    }

    // MARK: Slack

    private var slackCard: some View {
        let cfg = relay.config.slack
        let hasTokens = SlackChannel.botToken != nil && SlackChannel.appToken != nil
        return Card {
            HStack(spacing: 10) {
                Image(systemName: "number").foregroundStyle(Color(red: 0.38, green: 0.14, blue: 0.4)).frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Slack").font(.system(size: 13, weight: .semibold))
                    Text(!hasTokens ? "Not connected" : cfg.ownerID == nil ? "\(cfg.team ?? "Workspace") · waiting to pair" : "\(cfg.team ?? "Workspace") · paired")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                if hasTokens {
                    Button("Disconnect") {
                        Secrets.set("slack-bot", nil); Secrets.set("slack-app", nil)
                        relay.unpair(relay.slack)
                        relay.slack.stop()
                    }
                    .buttonStyle(.action(.destructive))
                }
            }
            if !hasTokens {
                Text("Slack buttons need your own Slack app. Create one from this manifest at api.slack.com/apps, install it, then make an app-level token with connections:write.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Copy manifest") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(SlackChannel.manifest, forType: .string)
                    }
                    .buttonStyle(.action(.secondary))
                    Button("Open Slack apps") { NSWorkspace.shared.open(URL(string: "https://api.slack.com/apps?new_app=1")!) }
                        .buttonStyle(.action(.secondary))
                }
                SecureField("Bot token (xoxb-…)", text: $slackBot).textFieldStyle(.roundedBorder)
                HStack {
                    SecureField("App token (xapp-…)", text: $slackApp).textFieldStyle(.roundedBorder)
                    Button(checking == "slack" ? "Checking…" : "Connect") { connectSlack() }
                        .buttonStyle(.action(.primary)).disabled(slackBot.isEmpty || slackApp.isEmpty || checking != nil)
                }
                if let n = relay.lastNote["slack"] { Text(n).font(.system(size: 11)).foregroundStyle(.red) }
            } else if cfg.ownerID == nil {
                pairingRow(relay.slack, how: "Send this to the Pitwall app in Slack (Apps → Pitwall → Messages):", command: "pair")
            }
        }
    }

    private func connectSlack() {
        Secrets.set("slack-bot", slackBot.trimmingCharacters(in: .whitespacesAndNewlines))
        Secrets.set("slack-app", slackApp.trimmingCharacters(in: .whitespacesAndNewlines))
        checking = "slack"
        relay.slack.check { team in
            checking = nil
            guard let team else {
                Secrets.set("slack-bot", nil); Secrets.set("slack-app", nil)
                relay.lastNote["slack"] = "Those tokens didn't work"
                return
            }
            slackBot = ""; slackApp = ""
            relay.lastNote["slack"] = nil
            relay.update { $0.slack.team = team }
            relay.restart(relay.slack)
            relay.startPairing(relay.slack)
        }
    }

    // MARK: Pairing

    @ViewBuilder private func pairingRow(_ c: AwayChannel, how: String, command: String) -> some View {
        if let p = relay.pairing, p.channel == c.id {
            VStack(alignment: .leading, spacing: 6) {
                Text(how).font(.system(size: 12)).foregroundStyle(.secondary)
                Text("\(command) \(p.code)").font(.system(size: 18, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                Text("Whoever sends it becomes the only account that can answer.").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        } else {
            Button("Pair my account") { relay.startPairing(c) }.buttonStyle(.action(.primary))
        }
    }
}
