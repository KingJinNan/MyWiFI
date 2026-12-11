import Foundation
import Security
import SystemConfiguration

typealias Values = [String: Any]
typealias Profile = [String: String]

struct WiFiError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func core(_ request: Values) throws -> Values {
    let data = try JSONSerialization.data(withJSONObject: request)
    guard let reply = mywifi_request(String(decoding: data, as: UTF8.self)) else {
        throw WiFiError("配置处理失败。")
    }
    defer { mywifi_free(reply) }
    let dataOut = Data(String(cString: reply).utf8)
    guard let result = try JSONSerialization.jsonObject(with: dataOut) as? Values else {
        throw WiFiError("配置结果无效。")
    }
    if let error = result["error"] as? String { throw WiFiError(error) }
    return result
}

func profile(_ ip: Values, _ dns: Values) -> Profile {
    ["ip": (ip["Addresses"] as? [String])?.first ?? "",
     "mask": (ip["SubnetMasks"] as? [String])?.first ?? "",
     "gateway": ip["Router"] as? String ?? "",
     "dns": (dns["ServerAddresses"] as? [String])?.joined(separator: ", ") ?? ""]
}

struct NetworkState {
    let id: String
    let name: String
    let ipv4: Values
    let dns: Values?
    let live: Profile

    func inspect(saved: Profile?) throws -> Values {
        var input: Values = ["action": "inspect", "method": ipv4["ConfigMethod"] ?? "",
                             "configured": profile(ipv4, dns ?? [:]), "live": live]
        input["saved"] = saved
        return try core(input)
    }

    func matches(_ other: NetworkState) -> Bool {
        id == other.id && (dns == nil) == (other.dns == nil) &&
        NSDictionary(dictionary: ipv4).isEqual(to: other.ipv4) &&
        NSDictionary(dictionary: dns ?? [:]).isEqual(to: other.dns ?? [:])
    }
}

private func scError(_ action: String) -> WiFiError {
    let code = SCError()
    return WiFiError("\(action)失败（\(String(cString: SCErrorString(code)))）。")
}

private struct WiFiService {
    let service: SCNetworkService
    let ip: SCNetworkProtocol
    let dns: SCNetworkProtocol?

    init(_ prefs: SCPreferences) throws {
        guard let set = SCNetworkSetCopyCurrent(prefs),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService] else {
            throw scError("读取当前网络位置")
        }
        let wifi = services.filter { service in
            guard SCNetworkServiceGetEnabled(service),
                  let iface = SCNetworkServiceGetInterface(service),
                  let type = SCNetworkInterfaceGetInterfaceType(iface) else { return false }
            return CFEqual(type, kSCNetworkInterfaceTypeIEEE80211)
        }
        guard wifi.count == 1 else {
            throw WiFiError(wifi.isEmpty ? "当前网络位置没有已启用的 Wi-Fi 服务。" : "当前网络位置有多个 Wi-Fi 服务，无法确定切换目标。")
        }
        service = wifi[0]
        guard let ipv4 = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeIPv4),
              SCNetworkProtocolGetEnabled(ipv4) else { throw WiFiError("该 Wi-Fi 服务没有启用 IPv4。") }
        ip = ipv4
        dns = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeDNS)
        if let dns, !SCNetworkProtocolGetEnabled(dns) { throw WiFiError("该 Wi-Fi 服务已停用 DNS 协议。") }
    }

    func snapshot(readLive: Bool) throws -> NetworkState {
        guard let id = SCNetworkServiceGetServiceID(service) as String?,
              let config = SCNetworkProtocolGetConfiguration(ip) as? Values else {
            throw scError("读取 Wi-Fi IPv4 配置")
        }
        var live = profile([:], [:])
        if readLive, let store = SCDynamicStoreCreate(nil, "MyWiFI" as CFString, nil, nil) {
            let ipKey = SCDynamicStoreKeyCreateNetworkServiceEntity(nil, kSCDynamicStoreDomainState, id as CFString, kSCEntNetIPv4) as String
            let dnsKey = SCDynamicStoreKeyCreateNetworkServiceEntity(nil, kSCDynamicStoreDomainState, id as CFString, kSCEntNetDNS) as String
            let state = SCDynamicStoreCopyMultiple(store, [ipKey, dnsKey] as CFArray, nil) as? Values
            live = profile(state?[ipKey] as? Values ?? [:], state?[dnsKey] as? Values ?? [:])
        }
        let dnsConfig = dns.map { SCNetworkProtocolGetConfiguration($0) as? Values ?? [:] }
        return NetworkState(id: id, name: SCNetworkServiceGetName(service) as String? ?? "Wi-Fi",
                            ipv4: config, dns: dnsConfig, live: live)
    }
}

func readNetwork() throws -> NetworkState {
    guard let prefs = SCPreferencesCreate(nil, "MyWiFI" as CFString, nil) else { throw scError("打开网络设置") }
    return try WiFiService(prefs).snapshot(readLive: true)
}

struct Change {
    let ipv4: Values
    let dns: Values?

    init(plan: Values, before: NetworkState) throws {
        guard let ipFields = plan["ipv4"] as? Values, let servers = plan["dns"] as? [String] else {
            throw WiFiError("网络配置不完整。")
        }
        var ip = before.ipv4
        for key in ["Addresses", "SubnetMasks", "Router", "DestAddresses", "BroadcastAddresses"] {
            ip.removeValue(forKey: key)
        }
        ip.merge(ipFields) { _, new in new }
        ipv4 = ip

        var resolvers = before.dns ?? [:]
        if servers.isEmpty {
            resolvers.removeValue(forKey: "ServerAddresses")
        } else {
            resolvers["ServerAddresses"] = servers
        }
        dns = before.dns == nil && servers.isEmpty ? nil : resolvers
    }
}

// Both protocol writes are staged in one locked preferences session. Only a
// failure after a successful commit needs a second, compensating commit.
func transact(stage: () throws -> Void, commit: () throws -> Void,
              apply: () throws -> Void, restore: () throws -> Void) throws {
    try stage()
    try commit()
    do {
        try apply()
    } catch let failure {
        do {
            try restore()
            try commit()
            try apply()
        } catch {
            throw WiFiError("\(failure.localizedDescription) 恢复原配置也失败，请在系统设置中核对 Wi-Fi。\(error.localizedDescription)")
        }
        throw WiFiError("\(failure.localizedDescription) 已恢复原配置。")
    }
}

func applyNetwork(plan: Values, expected: NetworkState) throws {
    var authorization: AuthorizationRef?
    let status = AuthorizationCreate(nil, nil, [], &authorization)
    guard status == errAuthorizationSuccess, let auth = authorization else {
        throw WiFiError("无法请求网络设置授权（\(status)）。")
    }
    defer { AuthorizationFree(auth, []) }
    guard let prefs = SCPreferencesCreateWithAuthorization(nil, "MyWiFI" as CFString, nil, auth) else {
        throw scError("打开网络设置")
    }
    guard SCPreferencesLock(prefs, false) else { throw scError("授权或锁定网络设置") }
    defer { SCPreferencesUnlock(prefs) }
    let wifi = try WiFiService(prefs)
    let before = try wifi.snapshot(readLive: false)
    guard before.matches(expected) else {
        throw WiFiError("Wi-Fi 设置已由其他程序更改。请核对刷新后的模式，再试一次。")
    }
    let next = try Change(plan: plan, before: before)

    func write(_ ip: Values, _ dns: Values?) throws {
        guard SCNetworkProtocolSetConfiguration(wifi.ip, ip as CFDictionary) else { throw scError("写入 IPv4") }
        var proto = SCNetworkServiceCopyProtocol(wifi.service, kSCNetworkProtocolTypeDNS)
        if let dns {
            if proto == nil {
                guard SCNetworkServiceAddProtocolType(wifi.service, kSCNetworkProtocolTypeDNS) else { throw scError("添加 DNS 协议") }
                proto = SCNetworkServiceCopyProtocol(wifi.service, kSCNetworkProtocolTypeDNS)
            }
            guard let proto, SCNetworkProtocolSetConfiguration(proto, dns as CFDictionary) else { throw scError("写入 DNS") }
        } else if proto != nil {
            guard SCNetworkServiceRemoveProtocolType(wifi.service, kSCNetworkProtocolTypeDNS) else { throw scError("恢复 DNS 协议") }
        }
    }

    try transact(stage: { try write(next.ipv4, next.dns) }, commit: {
        guard SCPreferencesCommitChanges(prefs) else { throw scError("保存网络设置") }
    }, apply: {
        guard SCPreferencesApplyChanges(prefs) else { throw scError("应用网络设置") }
    }, restore: { try write(before.ipv4, before.dns) })
}
