//
//  LivePlayerViewModel.swift
//  BilibiliLive
//
//  Created by yicheng on 2024/5/13.
//

import Alamofire
import Foundation
import SwiftyJSON

enum LiveError: String, LocalizedError {
    case noLiving
    case noPlaybackUrl
    case fetchApiFail

    var errorDescription: String? {
        rawValue
    }
}

class LivePlayerViewModel {
    init(room: LiveRoom) {
        self.room = room
        roomID = room.room_id
    }

    deinit {
        danMuProvider?.stop()
    }

    var onPluginReady: (([CommonPlayerPlugin]) -> Void)?
    var onError: ((String) -> Void)?

    private let playPlugin = URLPlayPlugin(referer: Keys.liveReferer, isLive: true)
    private let debugPlugin = DebugPlugin()

    func start() {
        playPlugin.onPlayFail = { [weak self] in
            self?.playerDidFailToPlay()
        }

        debugPlugin.additionDebugInfo = { [weak self] in
            self?.debugInfo() ?? ""
        }

        onPluginReady?([playPlugin, debugPlugin])
        Task {
            do {
                try await refreshRoomsID()
                try await initPlayer()

                let danmu = await initDanmu()
                self.onPluginReady?(danmu)

                if let info = await fetchDespInfo() {
                    let subtitle = "\(room.ownerName)·\(info.parent_area_name) \(info.area_name)"
                    let desp = "\(info.description)\nTags:\(info.tags ?? "")"
                    let infoPlugin = BVideoInfoPlugin(title: info.title, subTitle: subtitle, desp: desp, pic: room.pic, viewPoints: nil)
                    self.onPluginReady?([infoPlugin])
                } else {
                    let infoPlugin = BVideoInfoPlugin(title: room.title, subTitle: nil, desp: nil, pic: room.pic, viewPoints: nil)
                    self.onPluginReady?([infoPlugin])
                }
            } catch let err {
                await MainActor.run {
                    onError?(String(describing: err))
                }
            }
        }
    }

    func playerDidFailToPlay() {
        Task {
            do {
                playInfos = Array(playInfos.dropFirst())
                if playInfos.isEmpty {
                    retryCount += 1
                    if retryCount > 3 {
                        await MainActor.run {
                            onError?("播放失败")
                        }
                        return
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    try await initPlayer()
                    return
                } else {
                    try await playFirstInfo()
                }
            } catch let err {
                await MainActor.run {
                    onError?(err.localizedDescription)
                }
            }
        }
    }

    func debugInfo() -> String {
        return "\(allPlayInfos.first?.formate ?? "") \(allPlayInfos.first?.current_qn ?? 0) retry:\(retryCount)"
    }

    func fetchDespInfo() async -> WebRequest.LiveRoomInfo? {
        return try? await WebRequest.requestLiveBaseInfo(roomID: roomID)
    }

    // Private
    private var allPlayInfos = [LivePlayUrlInfo]()
    private var playInfos = [LivePlayUrlInfo]()
    private var roomID: Int
    private let room: LiveRoom
    private var danMuProvider: LiveDanMuProvider?
    private var retryCount = 0
    /// 本场开播时间（unix 秒），弹幕历史按它区分场次
    private var liveStartTime: TimeInterval?

    private func refreshRoomsID() async throws {
        let info = try await WebRequest.requestLiveRoomInit(roomID: roomID)
        if info.live_status != 1 {
            throw LiveError.noLiving
        }
        roomID = info.room_id
        liveStartTime = info.liveStartTime
    }

    private func initPlayer() async throws {
        allPlayInfos = []

        let streams = try await WebRequest.requestLiveStreams(roomID: roomID)

        for stream in streams {
            for content in stream.format {
                let formate = content.formatName
                let codecs = content.codec
                for codec in codecs {
                    let qn = codec.currentQn
                    let baseUrl = codec.baseurl
                    for url_info in codec.urlInfo {
                        let host = url_info.host
                        let extra = url_info.extra
                        let url = "\(host)\(baseUrl)\(extra)"
                        let playInfo = LivePlayUrlInfo(formate: formate, url: url, current_qn: qn)
                        allPlayInfos.append(playInfo)
                    }
                }
            }
        }

        // fmp4 优先，同一格式内按画质从高到低，画质相同时保持接口返回的线路顺序（offset 保证稳定）。
        // 原先分两次 sort，第二次的比较 `a.formate == "fmp4"` 不是严格弱序，会打乱第一次按画质排好的顺序
        allPlayInfos = allPlayInfos.enumerated()
            .sorted { a, b in
                let lhs = (a.element.formate == "fmp4" ? 0 : 1, -(a.element.current_qn ?? 0), a.offset)
                let rhs = (b.element.formate == "fmp4" ? 0 : 1, -(b.element.current_qn ?? 0), b.offset)
                return lhs < rhs
            }
            .map(\.element)

        Logger.debug("all info arry:\(allPlayInfos)")
        playInfos = allPlayInfos
        try await playFirstInfo()
    }

    func playFirstInfo() async throws {
        if let info = playInfos.first {
            Logger.debug("play => \(playInfos)")
            await MainActor.run {
                playPlugin.play(urlString: info.url)
            }
        } else {
            throw LiveError.noPlaybackUrl
        }
    }

    @MainActor private func initDanmu() async -> [CommonPlayerPlugin] {
        danMuProvider = LiveDanMuProvider(roomID: roomID, removeDup: Settings.enableDanmuRemoveDup)
        let danmuPlugin = DanmuViewPlugin(provider: danMuProvider!)

        // 弹幕历史只保留本场直播的
        let historyStore = LiveDanmuHistoryStore(roomID: roomID, sessionStart: liveStartTime)
        danMuProvider?.historyStore = historyStore
        Task { await historyStore.loadRemoteHistory() }

        try? await danMuProvider?.start()
        var plugins: [CommonPlayerPlugin] = [danmuPlugin, LiveDanmuHistoryPlugin(store: historyStore)]
        if Settings.danmuMask, Settings.vnMask {
            let plugin = MaskViewPugin(maskView: danmuPlugin.danMuView, maskProvider: VMaskProvider())
            plugins.append(plugin)
        }

        return plugins
    }
}

struct LivePlayUrlInfo {
    let formate: String?
    let url: String
    let current_qn: Int?
}

extension WebRequest.EndPoint {
    static let liveRoomInfo = "https://api.live.bilibili.com/room/v1/Room/get_info"
    static let liveRoomStream = "https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo"
    static let liveRoomInit = "https://api.live.bilibili.com/room/v1/Room/room_init"
}

extension WebRequest {
    struct LiveRoomInfo: Codable {
        let description: String
        let parent_area_name: String
        let title: String
        let tags: String?
        let area_name: String
        let hot_words: [String]?
    }

    static func requestLiveBaseInfo(roomID: Int) async throws -> LiveRoomInfo {
        return try await request(url: EndPoint.liveRoomInfo, parameters: ["room_id": roomID])
    }

    struct LiveRoomInit: Decodable {
        var live_status: Int
        var room_id: Int
        /// 本场开播时间（unix 秒），未开播或认不出时为 nil
        var liveStartTime: TimeInterval?

        enum CodingKeys: String, CodingKey {
            case live_status, room_id, live_time
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            live_status = try container.decode(Int.self, forKey: .live_status)
            room_id = try container.decode(Int.self, forKey: .room_id)
            // live_time 只给弹幕历史分场次用，格式认不出也不能让起播失败。
            // room_init 返回 unix 秒（未开播时是 -62170012800，即 0000 年），也兼容北京时间字符串
            let start: TimeInterval?
            if let seconds = try? container.decode(Double.self, forKey: .live_time) {
                start = seconds
            } else if let string = try? container.decode(String.self, forKey: .live_time) {
                start = LiveDanmuHistoryStore.parseBeijingTime(string)
            } else {
                start = nil
            }
            liveStartTime = start.flatMap { $0 > 0 ? $0 : nil }
        }
    }

    static func requestLiveRoomInit(roomID: Int) async throws -> LiveRoomInit {
        return try await request(url: EndPoint.liveRoomInit, parameters: ["id": roomID])
    }

    static func requestLiveStreams(roomID: Int) async throws -> [LiveStream] {
        struct LiveRoomStreamInfo: Codable {
            let playurl_info: PlayUrlInfo

            struct PlayUrlInfo: Codable {
                let playurl: PlayUrl
            }

            struct PlayUrl: Codable {
                let cid: Int
                let stream: [LiveStream]
            }
        }
        let info: LiveRoomStreamInfo = try await request(url: EndPoint.liveRoomStream,
                                                         parameters: ["room_id": roomID,
                                                                      "protocol": "1",
                                                                      "format": "0,1,2",
                                                                      "codec": "0,1",
                                                                      "qn": "10000",
                                                                      "platform": "web",
                                                                      "ptype": "8",
                                                                      "dolby": "5",
                                                                      "panorama": 1])
        return info.playurl_info.playurl.stream
    }
}

struct LiveStream: Codable {
    let format: [Format]
    let protocol_name: String

    struct Format: Codable {
        let formatName: String
        let codec: [Codec]
        let masterurl: String

        enum CodingKeys: String, CodingKey {
            case formatName = "format_name"
            case codec
            case masterurl = "master_url"
        }

        struct Codec: Codable {
            let urlInfo: [URLInfo]
            let codecName: String
            let currentQn: Int
            let baseurl: String

            enum CodingKeys: String, CodingKey {
                case urlInfo = "url_info"
                case codecName = "codec_name"
                case currentQn = "current_qn"
                case baseurl = "base_url"
            }

            struct URLInfo: Codable {
                let host: String
                let extra: String
            }
        }
    }
}
