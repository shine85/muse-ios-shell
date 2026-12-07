import SwiftUI

/// Native login form: identifier (email/phone) -> verification code.
/// Talks to AuthClient; on success the web view reloads already signed in.
struct LoginView: View {
    @ObservedObject var model: WebViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var identifier = ""
    @State private var password = ""
    @State private var code = ""
    @State private var twoFactorCode = ""
    @State private var codeSent = false
    @State private var needsTwoFactor = false
    @State private var twoFactorInfo: String?
    @State private var busy = false
    @State private var statusText: String?
    @State private var failureDiagnostic: String?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text("用 Meta 账号的邮箱或手机号登录，验证码会发到邮箱或短信。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                TextField("邮箱或手机号", text: $identifier)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.emailAddress)
                    .textFieldStyle(.roundedBorder)
                    .disabled(busy)

                if codeSent {
                    TextField("验证码", text: $code)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .disabled(busy)
                }

                if needsTwoFactor {
                    TextField("双重验证代码", text: $twoFactorCode)
                        .keyboardType(.numberPad)
                        .textFieldStyle(.roundedBorder)
                        .disabled(busy)

                    if let twoFactorInfo {
                        Text("可用方式：\(twoFactorInfo)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if let statusText {
                    ScrollView {
                        Text(statusText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                }

                if let failureDiagnostic {
                    DisclosureGroup("错误诊断（已脱敏）") {
                        Text(failureDiagnostic)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.footnote)
                }

                Button("提取接口名（调试）") {
                    Task {
                        busy = true
                        failureDiagnostic = nil
                        statusText = await model.extractAuthEndpoints()
                        busy = false
                    }
                }
                .disabled(busy)

                if !codeSent {
                    SecureField("密码（密码登录用）", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .disabled(busy)

                    Button("密码登录") {
                        Task { await loginWithPassword() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || identifier.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)

                    Button("发送验证码") {
                        Task { await sendCode() }
                    }
                    .disabled(busy || identifier.trimmingCharacters(in: .whitespaces).isEmpty)
                } else if needsTwoFactor {
                    Button("验证双重验证") {
                        Task { await verifyTwoFactor() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || twoFactorCode.trimmingCharacters(in: .whitespaces).isEmpty)
                } else {
                    Button("登录") {
                        Task { await verify() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || code.trimmingCharacters(in: .whitespaces).isEmpty)

                    Button("重新发送验证码") {
                        Task { await sendCode() }
                    }
                    .disabled(busy)
                }

                if busy {
                    ProgressView()
                }

                Spacer()
            }
            .padding()
            .navigationTitle("原生登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func sendCode() async {
        busy = true
        statusText = nil
        failureDiagnostic = nil
        do {
            let result = try await AuthClient.shared.requestCode(identifier: identifier.trimmingCharacters(in: .whitespaces))
            codeSent = true
            var note = "验证码已发送"
            if result.passwordLoginAvailable {
                note += "（此账号可密码登录，先试验证码）"
            }
            if !result.hasMuseAccount {
                note += "（服务器说此账号尚无 Muse 账号）"
            }
            statusText = note
        } catch {
            failureDiagnostic = (error as? AuthClient.AuthError)?.diagnostic
            statusText = "发送失败：\(error.localizedDescription)"
        }
        busy = false
    }

    private func verify() async {
        busy = true
        statusText = nil
        failureDiagnostic = nil
        do {
            let outcome = try await AuthClient.shared.verifyCode(
                identifier: identifier.trimmingCharacters(in: .whitespaces),
                code: code.trimmingCharacters(in: .whitespaces)
            )
            switch outcome {
            case .loggedIn(let diagnostic):
                await AuthClient.shared.syncCookiesToWebView()
                model.reload()
                if diagnostic.contains("/api/session HTTP 200") {
                    statusText = "登录成功"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { dismiss() }
                } else {
                    statusText = "接口走完但会话未生效，诊断：\n\(diagnostic)"
                }
            case .twoFactorRequired(let methods, let diagnostic):
                needsTwoFactor = true
                twoFactorInfo = methods
                statusText = "账号开了双重验证，请输入双重验证代码。\n\(diagnostic)"
            }
        } catch {
            failureDiagnostic = (error as? AuthClient.AuthError)?.diagnostic
            statusText = "登录失败：\(error.localizedDescription)"
        }
        busy = false
    }

    private func loginWithPassword() async {
        busy = true
        statusText = nil
        failureDiagnostic = nil
        do {
            let outcome = try await AuthClient.shared.loginWithPassword(
                identifier: identifier.trimmingCharacters(in: .whitespaces),
                password: password
            )
            switch outcome {
            case .loggedIn(let diagnostic):
                await AuthClient.shared.syncCookiesToWebView()
                model.reload()
                if diagnostic.contains("/api/session HTTP 200") {
                    statusText = "登录成功"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { dismiss() }
                } else {
                    statusText = "接口走完但会话未生效，诊断：\n\(diagnostic)"
                }
            case .twoFactorRequired(let methods, let diagnostic):
                needsTwoFactor = true
                codeSent = true
                twoFactorInfo = methods
                statusText = "账号开了双重验证，请输入双重验证代码。\n\(diagnostic)"
            }
        } catch {
            failureDiagnostic = (error as? AuthClient.AuthError)?.diagnostic
            statusText = "密码登录失败：\(error.localizedDescription)"
        }
        busy = false
    }

    private func verifyTwoFactor() async {
        busy = true
        statusText = nil
        failureDiagnostic = nil
        do {
            let diagnostic = try await AuthClient.shared.verifyTwoFactor(
                code: twoFactorCode.trimmingCharacters(in: .whitespaces)
            )
            await AuthClient.shared.syncCookiesToWebView()
            model.reload()
            if diagnostic.contains("/api/session HTTP 200") {
                statusText = "登录成功"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { dismiss() }
            } else {
                statusText = "双重验证走完但会话未生效，诊断：\n\(diagnostic)"
            }
        } catch {
            failureDiagnostic = (error as? AuthClient.AuthError)?.diagnostic
            statusText = "双重验证失败：\(error.localizedDescription)"
        }
        busy = false
    }
}
