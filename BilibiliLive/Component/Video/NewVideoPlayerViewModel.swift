//
//  NewVideoPlayerViewModel.swift
//  BilibiliLive
//
//  Created by yicheng on 2024/5/23.
//

import Combine
import UIKit

/// 详情页已请求到的播放器信息，aid 和 cid 都匹配时供播放器复用一次
struct InitialPlayerInfo {
    let aid: Int
    let cid: Int
    let info: PlayerInfo
}

struct PlayerDetailData {
    let aid: Int
    let cid: Int
    let epid: Int? // 港澳台解锁需要
    let seasonId: Int? // 番剧 season_id
    let subType: Int? // 0: 普通视频 1：番剧 2：电影 3：纪录片 4：国创 5：电视剧 7：综艺

    var playerStartPos: Int?
    var detail: VideoDetail?
    var clips: [VideoPlayURLInfo.ClipInfo]?
    var playerInfo: PlayerInfo?
    var videoPlayURLInfo: VideoPlayURLInfo

    var isBangumi: Bool {
        return epid ?? 0 > 0 || seasonId ?? 0 > 0
    }
}

class VideoPlayerViewModel {
    /// 每次发送的是一整组插件，接收方需先移除旧插件再添加（连播时整组重建）
    var onPluginReady = PassthroughSubject<[CommonPlayerPlugin], String>()
    var onExit: (() -> Void)?
    var nextProvider: VideoNextProvider?

    private var playInfo: PlayInfo
    private let danmuProvider = VideoDanmuProvider(enableDanmuFilter: Settings.enableDanmuFilter,
                                                   enableDanmuRemoveDup: Settings.enableDanmuRemoveDup)
    private var videoDetail: VideoDetail?
    private var initialPlayerInfo: InitialPlayerInfo?
    private var cancellable = Set<AnyCancellable>()
    private var danmuLoadTask: Task<Void, Never>?

    init(playInfo: PlayInfo, initialPlayerInfo: InitialPlayerInfo? = nil) {
        self.playInfo = playInfo
        self.initialPlayerInfo = initialPlayerInfo
    }

    /// 详情页已经请求过 VideoDetail，起播时直接复用，省掉一次请求。需在 load() 之前设置
    func useInitialVideoDetail(_ detail: VideoDetail?) {
        guard let detail, detail.View.aid == playInfo.aid else { return }
        videoDetail = detail
    }

    func load() async {
        do {
            let data = try await loadVideoInfo()
            let plugin = await generatePlayerPlugin(data)
            onPluginReady.send(plugin)
        } catch let err {
            onPluginReady.send(completion: .failure(err.localizedDescription))
        }
    }

    private func loadVideoInfo() async throws -> PlayerDetailData {
        try await initPlayInfo()
        let data = try await fetchVideoData()
        // 起播不等待首段弹幕：先重置弹幕状态，下载放到后台，媒体准备与弹幕请求并行
        let cid = data.cid
        let startPos = data.playerStartPos ?? 0
        danmuLoadTask?.cancel()
        danmuProvider.prepareVideo(cid: cid, startPos: startPos)
        danmuLoadTask = Task { [danmuProvider] in
            await danmuProvider.loadInitialDanmu(cid: cid, startPos: startPos)
        }
        return data
    }

    private func initPlayInfo() async throws {
        if !playInfo.isCidVaild {
            playInfo.cid = try await WebRequest.requestCid(aid: playInfo.aid)
        }
        BiliBiliUpnpDMR.shared.sendVideoSwitch(aid: playInfo.aid, cid: playInfo.cid ?? 0)
    }

    private func updateVideoDetailIfNeeded() async {
        // 只复用同一个视频的详情：连播切到其他视频（稍后再看、收藏夹等列表）时必须重新请求，
        // 否则标题、空降助手的 bvid、投屏时长都会沿用上一个视频
        guard videoDetail?.View.aid != playInfo.aid else { return }
        videoDetail = try? await WebRequest.requestDetailVideo(aid: playInfo.aid)
    }

    /// 只用一次：之后的连播、重播都要重新请求，才能拿到最新的播放进度
    private func takeInitialPlayerInfo() -> PlayerInfo? {
        guard let initial = initialPlayerInfo.take(), !playInfo.isBangumi,
              initial.aid == playInfo.aid, initial.cid == playInfo.cid else { return nil }
        return initial.info
    }

    private func fetchVideoData() async throws -> PlayerDetailData {
        assert(playInfo.isCidVaild)
        let aid = playInfo.aid
        let cid = playInfo.cid!
        var info = takeInitialPlayerInfo()
        async let detailUpdate: () = updateVideoDetailIfNeeded()
        let playData: VideoPlayURLInfo
        do {
            if playInfo.isBangumi {
                do {
                    playData = try await WebRequest.requestPcgPlayUrl(aid: aid, cid: cid)
                } catch let err as RequestError {
                    if case let .statusFail(code, _) = err,
                       code == -404 || code == -10403,
                       let data = try await fetchAreaLimitPcgVideoData()
                    {
                        playData = data
                    } else {
                        throw err
                    }
                }
            } else {
                playData = try await WebRequest.requestPlayUrl(aid: aid, cid: cid)
            }
        } catch let err {
            if case let .statusFail(code, message) = err as? RequestError {
                throw "\(code) \(message)，可能需要大会员"
            } else if info?.is_upower_exclusive == true {
                throw "该视频为充电专属视频 \(err)"
            } else {
                throw err
            }
        }

        // 取流成功后再请求播放器信息：两个接口并发可能触发风控，使取流只返回 v_voucher（上游 #229）
        if info == nil {
            info = try? await WebRequest.requestPlayerInfo(aid: aid, cid: cid)
        }
        _ = await detailUpdate

        var detail = PlayerDetailData(aid: aid, cid: cid, epid: playInfo.epid, seasonId: playInfo.seasonId, subType: playInfo.subType, detail: videoDetail, clips: playInfo.isBangumi ? playData.clip_info_list : nil, playerInfo: info, videoPlayURLInfo: playData)

        // 优先使用详情页传入的进度（番剧的进度只能从 user_status 获取）
        let lastPlayCid = playInfo.lastPlayCid ?? info?.last_play_cid ?? 0
        let playTimeInSecond = playInfo.playTimeInSecond ?? info?.playTimeInSecond ?? 0
        if lastPlayCid == cid, playData.dash.duration - playTimeInSecond > 5, Settings.continuePlay {
            detail.playerStartPos = playTimeInSecond
        }

        return detail
    }

    /// 连播：重新加载整组插件。片头片尾、空降助手、蒙版、投屏时长等都和视频绑定，
    /// 只换播放插件会让它们沿用上一个视频的数据
    private func playNext(newPlayInfo: PlayInfo) {
        playInfo = newPlayInfo
        Task {
            await load()
        }
    }

    @MainActor private func generatePlayerPlugin(_ data: PlayerDetailData) async -> [CommonPlayerPlugin] {
        // 上一组插件的订阅随插件一起作废
        cancellable.removeAll()
        let playPlugin = BVideoPlayPlugin(detailData: data)
        let danmu = DanmuViewPlugin(provider: danmuProvider)
        let upnp = BUpnpPlugin(duration: data.detail?.View.duration)
        let debug = DebugPlugin()
        debug.additionDebugInfo = { [weak playPlugin] in playPlugin?.networkDebugInfo ?? "" }
        let playSpeed = SpeedChangerPlugin()
        playSpeed.$currentPlaySpeed.sink { [weak danmu] speed in
            danmu?.danMuView.playingSpeed = speed.value
        }.store(in: &cancellable)

        let playlist = VideoPlayListPlugin(nextProvider: nextProvider)
        playlist.onPlayEnd = { [weak self] in
            self?.onExit?()
        }
        playlist.onPlayNextWithInfo = {
            [weak self] info in
            guard let self else { return }
            playNext(newPlayInfo: info)
        }

        var plugins: [CommonPlayerPlugin] = [playPlugin, danmu, playSpeed, upnp, debug, playlist]

        if let clips = data.clips {
            let clip = BVideoClipsPlugin(clipInfos: clips)
            plugins.append(clip)
        }

        if Settings.enableSponsorBlock != .none, let bvid = data.detail?.View.bvid, let duration = data.detail?.View.duration {
            let sponsor = SponsorSkipPlugin(bvid: bvid, duration: duration)
            plugins.append(sponsor)
        }

        if Settings.danmuMask {
            if let mask = data.playerInfo?.dm_mask,
               let video = data.videoPlayURLInfo.dash.video.first,
               mask.fps > 0
            {
                let maskProvider = BMaskProvider(info: mask, videoSize: CGSize(width: video.width ?? 0, height: video.height ?? 0))
                plugins.append(MaskViewPugin(maskView: danmu.danMuView, maskProvider: maskProvider))
            } else if Settings.vnMask {
                let maskProvider = VMaskProvider()
                plugins.append(MaskViewPugin(maskView: danmu.danMuView, maskProvider: maskProvider))
            }
        }

        if let detail = data.detail {
            // 默认视频标题作主标题 up主用户名作副标题
            var title = detail.title
            var subTitle = detail.ownerName
            // 分页播放时则以分页标题作主标题 up主用户名+视频标题作副标题
            let pages = detail.View.pages ?? []
            if pages.count > 1, let index = pages.firstIndex(where: { $0.cid == data.cid }) {
                let page = pages[index]
                title = page.part
                subTitle += "·\(detail.title)"
            }
            let infoPlugin = BVideoInfoPlugin(title: title, subTitle: subTitle, desp: detail.View.desc, pic: detail.pic, viewPoints: data.playerInfo?.view_points)
            plugins.append(infoPlugin)
            Logger.debug("infoPlugin: title: \(title) subTitle: \(subTitle)")
        }

        return plugins
    }
}

// 港澳台解锁
extension VideoPlayerViewModel {
    private func fetchAreaLimitPcgVideoData() async throws -> VideoPlayURLInfo? {
        guard Settings.areaLimitUnlock else { return nil }
        guard let epid = playInfo.epid, epid > 0 else { return nil }

        let season = try await WebRequest.requestBangumiSeasonView(epid: epid)
        let checkTitle = season.title.contains("僅") ? season.title : season.series_title
        let checkAreaList = parseAreaByTitle(title: checkTitle)
        guard !checkAreaList.isEmpty else { return nil }

        let playData = try await requestAreaLimitPcgPlayUrl(epid: epid, cid: playInfo.cid!, areaList: checkAreaList)
        return playData
    }

    private func requestAreaLimitPcgPlayUrl(epid: Int, cid: Int, areaList: [String]) async throws -> VideoPlayURLInfo? {
        for area in areaList {
            do {
                return try await WebRequest.requestAreaLimitPcgPlayUrl(epid: epid, cid: cid, area: area)
            } catch let err {
                if area == areaList.last {
                    throw err
                } else {
                    print(err)
                }
            }
        }
        return nil
    }

    private func parseAreaByTitle(title: String) -> [String] {
        if title.isMatch(pattern: "[仅|僅].*[东南亚|其他]") {
            // TODO: 未支持
            return []
        }

        var areas: [String] = []
        if title.isMatch(pattern: "僅.*台") {
            areas.append("tw")
        }
        if title.isMatch(pattern: "僅.*港") {
            areas.append("hk")
        }

        if areas.isEmpty {
            // 标题没有地区限制信息，返回尝试检测的区域
            return ["tw", "hk"]
        } else {
            return areas
        }
    }
}
