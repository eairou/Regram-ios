import Foundation
import UIKit
import CoreTelephony
import SwiftSignalKit
import Display
import TelegramCore
import ComponentFlow
import AccountContext
import AlertComponent
import AlertInputFieldComponent

// Debug Settings ▸ SIM Plan Check: asks iOS whether this iPhone has an active cellular plan for a phone number, the
// check India's SIM binding needs (`CTCellularPlanStatus`'s phone-number API, iOS 27+).
//
// Measured on iOS 27.2.1 (an iPhone with no Indian SIM), so testers in India can confirm the rest:
// - It needs no entitlement. The UPI calls of the same class (`getTokenWithCompletion`, `checkValidity(ofToken:)`) fail
//   with EPERM without `com.apple.developer.upi-device-validation`; these do not.
// - iOS offers it per number: Indian (+91) numbers were `notAuthorized` (a prompt can be requested), UAE, UK and US
//   numbers `restricted`.
// - `requestAuthorization` first matches the number against the device's plan: a +91 number that was not on the device
//   got a system alert "Unable to Verify Phone Number" (OK only) and `notSupported`.
// - Before authorization the hint reads `unavailable`/`high` for every number, so it is only asked for once authorized.

private struct SimPlanStatusCheckReport {
    let verdict: String
    let details: [String]

    var text: String {
        return ([self.verdict, ""] + self.details).joined(separator: "\n")
    }
}

// Country code's first digits and the last two: enough to tell numbers apart in a report or log, not to read one.
private func maskedPhoneNumber(_ number: String) -> String {
    let digits = Array(number.filter(\.isNumber))
    guard digits.count > 4 else {
        return "+" + String(repeating: "•", count: digits.count)
    }
    return "+" + String(digits.prefix(2)) + String(repeating: "•", count: digits.count - 4) + String(digits.suffix(2))
}

// "+", then digits only; nil unless it is a plausible E.164 number.
private func normalizedPhoneNumber(_ value: String) -> String? {
    let digits = value.filter(\.isNumber)
    guard (8 ... 15).contains(digits.count) else {
        return nil
    }
    return "+" + digits
}

private func deviceModelIdentifier() -> String {
    var systemInfo = utsname()
    uname(&systemInfo)
    return withUnsafeBytes(of: &systemInfo.machine) { buffer in
        String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
}

private func cellularLinesDescription() -> String {
    let info = CTTelephonyNetworkInfo()
    let radios = info.serviceCurrentRadioAccessTechnology ?? [:]
    if radios.isEmpty {
        return rgDebugText("no line with service", "无有服务的线路")
    }
    return radios.keys.sorted().map { key -> String in
        let radio = radios[key].map { $0.replacingOccurrences(of: "CTRadioAccessTechnology", with: "") } ?? "?"
        return key == info.dataServiceIdentifier ? rgDebugText("\(radio) (data)", "\(radio)（data）") : radio
    }.joined(separator: ", ")
}

private func errorDescription(_ error: Error) -> String {
    let error = error as NSError
    return "\(error.domain) \(error.code): \(error.localizedDescription)"
}

@available(iOS 27.0, *)
private func authorizationName(_ value: CTCellularPlanStatusAuthorization) -> String {
    switch value {
    case .notAuthorized:
        return rgDebugText("notAuthorized", "notAuthorized（未授权）")
    case .authorized:
        return rgDebugText("authorized", "authorized（已授权）")
    case .restricted:
        return rgDebugText("restricted", "restricted（受限）")
    case .notSupported:
        return rgDebugText("notSupported", "notSupported（不支持）")
    @unknown default:
        return rgDebugText("unknown (\(value.rawValue))", "unknown（未知）（\(value.rawValue)）")
    }
}

@available(iOS 27.0, *)
@MainActor
private func runSimPlanStatusCheck(phoneNumber: String) async -> SimPlanStatusCheckReport {
    let clock = ContinuousClock()
    var steps: [String] = []
    func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = clock.now - start
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    var authorization: CTCellularPlanStatusAuthorization?
    var failure: String?

    var start = clock.now
    do {
        let value = try await CTCellularPlanStatus.authorizationStatus(forPhoneNumber: phoneNumber)
        authorization = value
        steps.append(rgDebugText("Status: \(authorizationName(value)) (\(milliseconds(since: start)) ms)", "状态：\(authorizationName(value))（\(milliseconds(since: start)) ms）"))
    } catch let error {
        failure = errorDescription(error)
        steps.append(rgDebugText("Status: error \(errorDescription(error))", "状态：错误 \(errorDescription(error))"))
    }

    if authorization == .notAuthorized {
        start = clock.now
        do {
            let value = try await CTCellularPlanStatus.requestAuthorization(forPhoneNumber: phoneNumber)
            authorization = value
            steps.append(rgDebugText("Request: \(authorizationName(value)) (\(milliseconds(since: start)) ms)", "请求：\(authorizationName(value))（\(milliseconds(since: start)) ms）"))
        } catch let error {
            failure = errorDescription(error)
            steps.append(rgDebugText("Request: error \(errorDescription(error))", "请求：错误 \(errorDescription(error))"))
        }
    }

    var hint: (CTCellularPlanStatusAvailability, CTCellularPlanStatusAvailabilityConfidence)?
    if authorization == .authorized {
        start = clock.now
        do {
            let value = try await CTCellularPlanStatus.hint(forPhoneNumber: phoneNumber)
            hint = value
            let availability = value.0 == .available ? rgDebugText("available", "available（可用）") : "unavailable（不可用）"
            let confidence = value.1 == .high ? rgDebugText("high", "high（高）") : "low（低）"
            steps.append(rgDebugText("Hint: \(availability), \(confidence) confidence (\(milliseconds(since: start)) ms)", "提示：\(availability)，\(confidence) 置信度（\(milliseconds(since: start)) ms）"))
        } catch let error {
            failure = errorDescription(error)
            steps.append(rgDebugText("Hint: error \(errorDescription(error))", "提示：错误 \(errorDescription(error))"))
        }
    }

    let verdict: String
    if let hint {
        switch (hint.0, hint.1) {
        case (.available, .high):
            verdict = rgDebugText("PASS: iOS reports an active plan for this number on this iPhone.", "PASS：iOS 报告此 iPhone 上有该号码的有效套餐。")
        case (.available, _):
            verdict = rgDebugText("LIKELY: iOS reports a plan for this number on this iPhone, with low confidence.", "LIKELY：iOS 报告此 iPhone 上有该号码的套餐，但置信度低。")
        case (_, .high):
            verdict = rgDebugText("FAIL: iOS reports no active plan for this number on this iPhone.", "FAIL：iOS 报告此 iPhone 上没有该号码的有效套餐。")
        default:
            verdict = rgDebugText("UNKNOWN: iOS can't tell whether this number's plan is active (low confidence).", "UNKNOWN：iOS 无法判断该号码的套餐是否有效（置信度低）。")
        }
    } else if let failure, authorization != .restricted, authorization != .notSupported {
        verdict = rgDebugText("ERROR: \(failure)", "ERROR：\(failure)")
    } else {
        switch authorization {
        case .restricted?:
            verdict = rgDebugText("NOT OFFERED: iOS doesn't offer this check for this number.", "NOT OFFERED：iOS 不为该号码提供此检查。")
        case .notSupported?:
            verdict = rgDebugText("NO MATCH: iOS couldn't match this number to a plan on this iPhone.", "NO MATCH：iOS 无法将该号码与此 iPhone 上的套餐匹配。")
        case .notAuthorized?:
            verdict = rgDebugText("DENIED: permission to check this number was not given.", "DENIED：未获得检查该号码的权限。")
        default:
            verdict = rgDebugText("ERROR: no result.", "ERROR：无结果。")
        }
    }

    let details = [
        rgDebugText("Number: \(maskedPhoneNumber(phoneNumber))", "号码：\(maskedPhoneNumber(phoneNumber))")
    ] + steps + [
        rgDebugText("Lines: \(cellularLinesDescription())", "线路：\(cellularLinesDescription())"),
        rgDebugText("Device: \(deviceModelIdentifier()), iOS \(UIDevice.current.systemVersion)", "设备：\(deviceModelIdentifier())，iOS \(UIDevice.current.systemVersion)"),
        rgDebugText("Time: \(ISO8601DateFormatter().string(from: Date()))", "时间：\(ISO8601DateFormatter().string(from: Date()))")
    ]
    return SimPlanStatusCheckReport(verdict: verdict, details: details)
}

private func presentSimPlanStatusResult(context: AccountContext, phoneNumber: String, report: SimPlanStatusCheckReport, present: @escaping (ViewController) -> Void) {
    Logger.shared.log("SimPlanCheck", ([report.verdict] + report.details).joined(separator: " | "))

    let controller = AlertScreen(
        context: context,
        configuration: AlertScreen.Configuration(actionAlignment: .vertical),
        content: [
            AnyComponentWithIdentity(id: "title", component: AnyComponent(AlertTitleComponent(title: rgDebugText("SIM Plan Check", "SIM 套餐检查")))),
            AnyComponentWithIdentity(id: "text", component: AnyComponent(AlertTextComponent(content: .plain(report.text))))
        ],
        actions: [
            .init(title: rgDebugText("Copy", "复制"), action: {
                UIPasteboard.general.string = report.text
            }),
            .init(title: rgDebugText("Check Again", "再次检查"), action: {
                runSimPlanStatusCheckAndPresent(context: context, phoneNumber: phoneNumber, present: present)
            }),
            .init(title: rgDebugText("OK", "确定"), type: .default)
        ]
    )
    present(controller)
}

private func runSimPlanStatusCheckAndPresent(context: AccountContext, phoneNumber: String, present: @escaping (ViewController) -> Void) {
    guard #available(iOS 27.0, *) else {
        return
    }
    Task { @MainActor in
        let report = await runSimPlanStatusCheck(phoneNumber: phoneNumber)
        presentSimPlanStatusResult(context: context, phoneNumber: phoneNumber, report: report, present: present)
    }
}

private func presentSimPlanOtherNumberInput(context: AccountContext, present: @escaping (ViewController) -> Void) {
    let inputState = AlertInputFieldComponent.ExternalState()
    var applyImpl: (() -> Void)?
    let controller = AlertScreen(
        context: context,
        configuration: AlertScreen.Configuration(allowInputInset: true),
        content: [
            AnyComponentWithIdentity(id: "title", component: AnyComponent(AlertTitleComponent(title: rgDebugText("Other Number", "其他号码")))),
            AnyComponentWithIdentity(id: "text", component: AnyComponent(AlertTextComponent(content: .plain(rgDebugText("With the country code, for example +91 98765 43210.", "请带国家/地区代码，例如 +91 98765 43210。"))))),
            AnyComponentWithIdentity(id: "input", component: AnyComponent(AlertInputFieldComponent(
                context: context,
                initialValue: "+",
                placeholder: "+91 98765 43210",
                hasClearButton: true,
                keyboardType: .phonePad,
                autocapitalizationType: .none,
                autocorrectionType: .no,
                isInitiallyFocused: true,
                externalState: inputState,
                returnKeyAction: {
                    applyImpl?()
                }
            )))
        ],
        actions: [
            .init(title: rgDebugText("Cancel", "取消")),
            .init(title: rgDebugText("Check", "检查"), type: .default, action: {
                applyImpl?()
            }, autoDismiss: false)
        ]
    )
    applyImpl = { [weak controller] in
        guard let phoneNumber = normalizedPhoneNumber(inputState.value) else {
            inputState.animateError()
            return
        }
        controller?.dismiss()
        runSimPlanStatusCheckAndPresent(context: context, phoneNumber: phoneNumber, present: present)
    }
    present(controller)
}

func presentSimPlanStatusCheck(context: AccountContext, present: @escaping (ViewController) -> Void) {
    guard #available(iOS 27.0, *) else {
        present(AlertScreen(context: context, content: [
            AnyComponentWithIdentity(id: "title", component: AnyComponent(AlertTitleComponent(title: rgDebugText("SIM Plan Check", "SIM 套餐检查")))),
            AnyComponentWithIdentity(id: "text", component: AnyComponent(AlertTextComponent(content: .plain(rgDebugText("Needs iOS 27 or later. This iPhone runs iOS \(UIDevice.current.systemVersion).", "需要 iOS 27 或更高版本。此 iPhone 运行的是 iOS \(UIDevice.current.systemVersion)。")))))
        ], actions: [.init(title: rgDebugText("OK", "确定"), type: .default)]))
        return
    }

    let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: context.account.peerId))
    |> deliverOnMainQueue).start(next: { peer in
        var accountNumber: String?
        if case let .user(user) = peer, let phone = user.phone {
            accountNumber = normalizedPhoneNumber(phone)
        }

        var actions: [AlertScreen.Action] = []
        if let accountNumber {
            actions.append(.init(title: rgDebugText("Account Number (…\(accountNumber.suffix(2)))", "账号号码（…\(accountNumber.suffix(2))）"), type: .default, action: {
                runSimPlanStatusCheckAndPresent(context: context, phoneNumber: accountNumber, present: present)
            }))
        }
        actions.append(.init(title: rgDebugText("Other Number…", "其他号码…"), action: {
            presentSimPlanOtherNumberInput(context: context, present: present)
        }))
        actions.append(.init(title: rgDebugText("Cancel", "取消")))

        present(AlertScreen(
            context: context,
            configuration: AlertScreen.Configuration(actionAlignment: .vertical),
            content: [
                AnyComponentWithIdentity(id: "title", component: AnyComponent(AlertTitleComponent(title: rgDebugText("SIM Plan Check", "SIM 套餐检查")))),
                AnyComponentWithIdentity(id: "text", component: AnyComponent(AlertTextComponent(content: .plain(rgDebugText("iOS checks whether this iPhone has an active mobile plan for a phone number. The first check of a number asks for permission.", "iOS 会检查此 iPhone 是否有该电话号码的有效移动套餐。首次检查某个号码时会请求权限。")))))
            ],
            actions: actions
        ))
    })
}
