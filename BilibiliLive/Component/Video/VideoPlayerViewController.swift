//
//  VideoPlayerViewController.swift
//  BilibiliLive
//
//  Created by yicheng on 2024/5/23.
//

import AVKit
import Combine
import UIKit

struct PlayInfo {
    let aid: Int
    var cid: Int? = 0
    var epid: Int? = 0 // 港澳台解锁需要
    var seasonId: Int? = 0 // 番剧 season_id
    var ctime: Int? = 0
    var subType: Int? = nil // 0: 普通视频 1：番剧 2：电影 3：纪录片 4：国创 5：电视剧 7：综艺
    /// 详情页已获取的续播位置；番剧的进度来自 user_status，播放器信息接口里拿不到
    var lastPlayCid: Int?
    var playTimeInSecond: Int?

    var isCidVaild: Bool {
        return cid ?? 0 > 0
    }

    var isBangumi: Bool {
        return epid ?? 0 > 0 || seasonId ?? 0 > 0
    }
}

class VideoNextProvider {
    init(seq: [PlayInfo]) {
        playSeq = seq
    }

    /// 当前播放的是 playSeq[index]，序列第一项就是起播的视频
    private var index = 0
    private let playSeq: [PlayInfo]

    var count: Int { playSeq.count }

    /// 回到序列开头，下一次 getNext 返回第一项。原先重置为 0，循环时会跳过第一项
    func reset() {
        index = -1
    }

    func getNext() -> PlayInfo? {
        index += 1
        if index < playSeq.count {
            return playSeq[index]
        }
        return nil
    }
}

class VideoPlayerViewController: CommonPlayerViewController {
    /// 详情页传入的视频详情，交给 viewModel 复用（需在显示播放器之前设置）
    var data: VideoDetail? {
        didSet { viewModel.useInitialVideoDetail(data) }
    }

    var nextProvider: VideoNextProvider?

    init(playInfo: PlayInfo, initialPlayerInfo: InitialPlayerInfo? = nil) {
        viewModel = VideoPlayerViewModel(playInfo: playInfo, initialPlayerInfo: initialPlayerInfo)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private let viewModel: VideoPlayerViewModel
    private var cancelable = Set<AnyCancellable>()

    override func viewDidLoad() {
        super.viewDidLoad()
        viewModel.nextProvider = nextProvider
        viewModel.onPluginReady.receive(on: DispatchQueue.main).sink { [weak self] completion in
            switch completion {
            case let .failure(err):
                self?.showErrorAlertAndExit(message: err)
            default:
                break
            }
        } receiveValue: { [weak self] plugins in
            self?.removeAllPlugins()
            plugins.forEach { self?.addPlugin(plugin: $0) }
        }.store(in: &cancelable)
        viewModel.onExit = { [weak self] in
            self?.dismiss(animated: true)
        }
        Task {
            await viewModel.load()
        }
    }
}
