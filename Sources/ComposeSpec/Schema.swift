protocol YAMLKey: RawRepresentable, Hashable where RawValue == String {}

enum ProjectKey: String, YAMLKey {
    case name, services, networks
}

enum ServiceKey: String, YAMLKey {
    case image, build
    case pullPolicy = "pull_policy"

    case entrypoint, command, environment, restart
    case useInit = "init"
    case dependsOn = "depends_on"

    case volumes, ports, networks, dns
    case networkMode = "network_mode"
}

enum BuildKey: String, YAMLKey { case context, dockerfile, args, target }
enum DependencyKey: String, YAMLKey { case condition }


enum VolumeKey: String, YAMLKey {
    case type, source, target, bind
    case readOnly = "read_only"
}

enum BindKey: String, YAMLKey { case createHostPath = "create_host_path" }

enum PortKey: String, YAMLKey {
    case target, published
    case transport = "protocol"
    case hostIP = "host_ip"
}


enum NetworkKey: String, YAMLKey { case `internal`, ipam }
enum IPAMKey: String, YAMLKey { case config }
enum RangeKey: String, YAMLKey { case subnet }

enum LinkKey: String, YAMLKey {
    case ip = "ipv4_address"
    case mac = "mac_address"
}


typealias ServiceOutput = [ServiceKey: Any]

extension Dictionary where Key: YAMLKey {
    var yaml: [String: Value] {
        [String: Value](uniqueKeysWithValues: map { ($0.key.rawValue, $0.value) })
    }
}
