import Foundation

public struct ConnectionProfile: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var group: String
    public var protocolType: ProtocolType
    public var host: String
    public var port: Int
    public var username: String
    public var isAnonymous: Bool
    public var initialPath: String
    public var preferredEncoding: RemoteEncodingOption
    public var ftpTransferMode: FTPTransferMode
    public var trustSelfSignedCert: Bool
    public var sshPrivateKeyPath: String
    // TFTP
    public var tftpBlockSize: Int
    public var tftpMode: TFTPMode
    // S3
    public var s3Endpoint: String
    public var s3Region: String
    public var s3Bucket: String
    public var s3UsePathStyle: Bool
    public var s3AccessKeyID: String
    // Runtime metadata
    public var lastConnectedAt: Date?

    public init(
        id: UUID = UUID(),
        name: String = "",
        group: String = "常用服务器",
        protocolType: ProtocolType = .ftp,
        host: String = "",
        port: Int? = nil,
        username: String = "",
        isAnonymous: Bool = false,
        initialPath: String = "/",
        preferredEncoding: RemoteEncodingOption = .auto,
        ftpTransferMode: FTPTransferMode = .auto,
        trustSelfSignedCert: Bool = true,
        sshPrivateKeyPath: String = "",
        tftpBlockSize: Int = 1468,
        tftpMode: TFTPMode = .octet,
        s3Endpoint: String = "",
        s3Region: String = "us-east-1",
        s3Bucket: String = "",
        s3UsePathStyle: Bool = true,
        s3AccessKeyID: String = "",
        lastConnectedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.group = group
        self.protocolType = protocolType
        self.host = host
        self.port = port ?? protocolType.defaultPort
        self.username = username
        self.isAnonymous = isAnonymous
        self.initialPath = initialPath.isEmpty ? "/" : initialPath
        self.preferredEncoding = preferredEncoding
        self.ftpTransferMode = ftpTransferMode
        self.trustSelfSignedCert = trustSelfSignedCert
        self.sshPrivateKeyPath = sshPrivateKeyPath
        self.tftpBlockSize = tftpBlockSize
        self.tftpMode = tftpMode
        self.s3Endpoint = s3Endpoint
        self.s3Region = s3Region
        self.s3Bucket = s3Bucket
        self.s3UsePathStyle = s3UsePathStyle
        self.s3AccessKeyID = s3AccessKeyID
        self.lastConnectedAt = lastConnectedAt
    }

    public var displayTitle: String {
        if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        if protocolType == .s3 {
            let bucketPart = s3Bucket.isEmpty ? "S3" : s3Bucket
            return s3Endpoint.isEmpty ? bucketPart : "\(bucketPart) (\(endpointHost))"
        }
        return host.isEmpty ? "未命名连接" : "\(host):\(port)"
    }

    private var normalizedS3EndpointComponents: URLComponents? {
        let epRaw = s3Endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !epRaw.isEmpty else { return nil }
        let withScheme = (epRaw.lowercased().hasPrefix("http://") || epRaw.lowercased().hasPrefix("https://"))
            ? epRaw
            : "https://\(epRaw)"
        return URLComponents(string: withScheme)
    }

    public var endpointHost: String {
        if protocolType == .s3 {
            if let comps = normalizedS3EndpointComponents, let h = comps.host, !h.isEmpty {
                return h
            }
            let region = s3Region.trimmingCharacters(in: .whitespacesAndNewlines)
            let effRegion = region.isEmpty ? "us-east-1" : region
            return host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "s3.\(effRegion).amazonaws.com"
                : host.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var effectiveUsername: String {
        if isAnonymous && protocolType.isFTPFamily {
            return "anonymous"
        }
        if protocolType == .s3 {
            return s3AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Unique key identifying this server + user for directory update snapshots.
    public var snapshotServerKey: String {
        if protocolType == .s3 {
            let regionRaw = s3Region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let effRegion = regionRaw.isEmpty ? "us-east-1" : regionRaw
            let bucket = s3Bucket.trimmingCharacters(in: .whitespacesAndNewlines)
            let ak = s3AccessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
            let ep: String
            if let comps = normalizedS3EndpointComponents, let h = comps.host, !h.isEmpty {
                let scheme = (comps.scheme ?? "https").lowercased()
                let hostLower = h.lowercased()
                let portPart: String
                if let p = comps.port {
                    let isDefault = (scheme == "http" && p == 80) || (scheme == "https" && p == 443)
                    portPart = isDefault ? "" : ":\(p)"
                } else {
                    portPart = ""
                }
                var pathPart = comps.path
                while pathPart.hasSuffix("/") { pathPart.removeLast() }
                ep = "\(scheme)://\(hostLower)\(portPart)\(pathPart)"
            } else {
                ep = "aws-\(effRegion)"
            }
            return "s3://\(ak)@\(ep)/\(bucket)"
        }
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(protocolType.rawValue)://\(effectiveUsername.lowercased())@\(cleanHost):\(port)"
    }
}
