//
//  ChannelViewModel.swift
//  SceytChatUIKit
//
//  Created by Hovsep Keropyan on 29.09.22.
//  Copyright © 2022 Sceyt LLC. All rights reserved.
//

import SceytChat
import UIKit
import Combine
import CoreData

open class ChannelViewModel: NSObject, ChatClientDelegate, ChannelDelegate, UnreadMentionsManagerDelegate {
    /// Sends and fetches this object's attachments. The app's shared transfer unless replaced
    /// (a test, or a screen with its own transfer).
    public var attachmentTransfer: AttachmentTransfer = fileProvider

    public typealias ChangeItem = LazyDatabaseObserver<MessageDTO, ChatMessage>.ChangeItemPaths
    //MARK: Events
    @Published public var event: Event?
    @Published public var newMessageCount: UInt64 = 0
    @Published public var newMentionCount: UInt64 = 0
    @Published public var peerPresence: Presence?
    
    @Published public var isEditing: Bool = false
    @Published public var isSearching: Bool = false
    @Published public var isSearchResultsLoading: Bool = false
    @Published public var selectedMessages = Set<MessageLayoutModel>()
    @Published public var searchResult: MessageSearchCoordinator!
    
    //MARK: Delegate identifier
    public let clientDelegateIdentifier = NSUUID().uuidString
    public let channelDelegateIdentifier = NSUUID().uuidString
    
    //MARK: public properties
    /// `userInfo` key carrying the `ChannelId` of a `.didSendUserMessage` notification.
    public static let didSendUserMessageChannelIdKey = "channelId"

    public private(set) var provider: ChannelMessageProvider
    public private(set) var messageSender: ChannelMessageSender
    public private(set) var channelCreator: ChannelCreator
    public private(set) var loadRangeProvider: LoadRangeProvider
    public private(set) var messageMarkerProvider: ChannelMessageMarkerProvider
    public private(set) lazy var channelProvider = Components.channelProvider
        .init(channelId: channel.id)
    public private(set) lazy var pinnedMessageProvider = Components.channelPinnedMessageProvider
        .init(channelId: channel.id)
    
    public var chatClient: ChatClient {
        SceytChatUIKit.shared.chatClient
    }
    
    public let presenceProvider = PresenceProvider.default

    // MARK: - Unread Mentions Management

    public lazy var unreadMentionsManager = UnreadMentionsManager(channelId: channel.id)

    /// Mention message ids already deducted from `newMentionCount` because the user
    /// saw them on screen. Prevents double-deduction across display passes and lets
    /// the deferred cache refresh reconcile against what was already seen.
    private var displayedMentionMessageIds = Set<MessageId>()

    /// True once `refreshUnreadMentions()` has completed, making
    /// `unreadMentionsManager.remainingUnreadMentionsCount` authoritative. Until then
    /// `newMentionCount` holds the server-seeded value and on-screen mentions are
    /// deducted from it arithmetically.
    private var isUnreadMentionsCacheLoaded = false

    //MARK: Message observer
    open lazy var messageObserver: LazyMessagesObserver = {
        createMessageObserver()
    }()
    
    private func createMessageObserver() -> LazyMessagesObserver {
        LazyMessagesObserver(channelId: channel.id, loadRangeProvider: loadRangeProvider) { [weak self] in
            let message = $0.convert()
            self?.updateUnreadIndexIfNeeded(message: message)
            self?.createLayoutModel(for: message)
            return message
        }
    }
    
    //MARK: Channel observer
    open lazy var channelObserver: DatabaseObserver<ChannelDTO, ChatChannel> = {
        DatabaseObserver<ChannelDTO, ChatChannel>(
            request: ChannelDTO.fetchRequest()
                .fetch(predicate: .init(format: "id == %lld", channel.id))
                .sort(descriptors: [.init(keyPath: \ChannelDTO.sortingKey, ascending: false)]),
            context: SceytChatUIKit.shared.database.viewContext
        ) { $0.convert() }
    }()
    
    open lazy var linkMetadataProvider = LinkMetadataProvider()
    
    private var _previewer: AttachmentPreviewDataSource?

    open var previewer: AttachmentPreviewDataSource {
        if let _previewer { return _previewer }
        let previewer = AttachmentPreviewDataSource(channel: channel)
        _previewer = previewer
        return previewer
    }

    /// The previewer only when it has already been built. Refresh paths use this so a
    /// channel where no media was ever opened does not pay for a data source, an
    /// attachment provider and a live DB observer just to be refreshed.
    open var loadedPreviewer: AttachmentPreviewDataSource? { _previewer }
    
    public let attachmentUploadInfo = MessageAttachmentUploadInfo.default
    open var isUnsubscribedChannel: Bool {
        guard channel.channelType == .broadcast
        else { return false }
        return channel.userRole == nil
    }
    
    open var isReadOnlyChannel: Bool {
        channel.channelType == .broadcast &&
        !(channel.userRole == SceytChatUIKit.shared.config.memberRolesConfig.owner ||
          channel.userRole == SceytChatUIKit.shared.config.memberRolesConfig.admin)
    }
    
    open var isDirectChat: Bool {
        channel.channelType == .direct
    }
    
    open var isDeletedUser: Bool {
        isDirectChat && channel.peer?.state == .deleted && !channel.isSelfChannel
    }
    
    public var channel: ChatChannel {
        didSet {
            markAsReadIfNeeded()
        }
    }
    
    public let threadMessage: ChatMessage?
    @Atomic public private(set) var layoutModels = [Key: MessageLayoutModel]()
    
    public private(set) var lastDisplayedMessageId: MessageId = 0
    public private(set) var selectedMessageForAction: (ChatMessage, MessageAction)?
    public private(set) var hasLoadedInitialMessages: Bool = false
    public static var messagesFetchLimit: UInt = 50

    open var canUpdateUnreadPosition = true

    //MARK: private properties
    private var schedulers = [UserId: Scheduler]()
    private var isFetchingData = false
    private var isInitialLoad = true
    /// Whether the one-shot unread ("New messages") open-anchor scroll has been
    /// emitted. Mid-session observer restarts re-deliver `isInitial` change
    /// events; without this guard they would re-anchor the viewport to the
    /// stale `lastDisplayedMessageId` on every restart (see `onDidChangeEvent`).
    private var didEmitUnreadAnchorScroll = false
    /// Whether any `isInitial` snapshot has been consumed (anchored open,
    /// scroll-and-select, or the plain first render). Once true, a later
    /// `isInitial` event can only be a mid-session observer-restart
    /// redelivery — routed to the position-preserving reload. Kept separate
    /// from `isInitialLoad`, whose value also steers `loadLastMessages`'
    /// `before` paging and must keep its original lifecycle.
    private var hasConsumedInitialSnapshot = false
    private var loadLastMessagesAfterConnect = false
    private var lastLoadPrevMessageId: MessageId = 0
    private var lastLoadNextMessageId: MessageId = 0
    private var lastLoadNearMessageId: MessageId = 0
    private(set) var scrollToMessageIdIfSearching: MessageId = 0
    open private(set) var scrollToRepliedMessageId: MessageId = 0

    /// Identity of the navigation the list is currently trying to reach. Bumped by every
    /// armed navigation (reply/pin jump, mention, search, jump-to-latest, and anything
    /// that drops the targets), and captured by each of their async stages, which bail
    /// when it has moved on. Without it a jump has no identity that survives its own
    /// round trip: the previous landing's delayed reset wiped the next jump's target, and
    /// a superseded load still re-anchored the window on the target the user had left.
    private(set) var navigationGeneration: Int = 0
    /// The parent a network near-load is currently fetching, or 0. The SDK's message
    /// query is single-flight, so a second reply jump arriving meanwhile cannot start its
    /// own load; it waits in `pendingReplyJumpMessageId` and runs when this one returns.
    private var replyNearLoadInFlight: MessageId = 0
    /// A reply jump that arrived while `replyNearLoadInFlight` was busy. Only the newest
    /// is kept: two taps in flight can only mean the user changed their mind.
    private var pendingReplyJumpMessageId: MessageId = 0
    private(set) var scrollToUnreadMentionMessageId: MessageId = 0
    private(set) var searchDirection: SearchDirection = .none
    private var markMessagesQueue = DispatchQueue(label: "com.sceytchat.uikit.mark_messages")
    @Atomic private var markMessagesTaskStarted = false
    @Atomic private var lasMarkDisplayedMessageId: MessageId = 0
    @Atomic private var lastPendingMarkDisplayedMessageId: MessageId = 0
    @Atomic private var isAppActive: Bool = true
    @Atomic private var isRestartingMessageObserver: DataReloadingType = .none
    @Atomic private var pendingPollVotes: [MessageId: Bool] = [:]
    
    // MARK: internal properties
    var lastNavigatedIndexPath: IndexPath?
    
    //MARK: required init
    public required init(
        channel: ChatChannel,
        threadMessage: ChatMessage? = nil,
        scrollToMessageId: MessageId = 0
    ) {
        
        provider = Components.channelMessageProvider.init(
            channelId: channel.id,
            threadMessageId: threadMessage?.id
        )
        provider.queryLimit = Self.messagesFetchLimit
        messageSender = Components.channelMessageSender
            .init(channelId: channel.id, threadMessageId: threadMessage?.id)
        channelCreator = Components.channelCreator.init()
        messageMarkerProvider = Components.channelMessageMarkerProvider.init(channelId: channel.id)
        loadRangeProvider = Components.loadRangeProvider.init()
        self.channel = channel
        self.threadMessage = threadMessage
        if let lastMessage = channel.lastMessage {
            logger.verbose("[ChannelViewModel] init lastMessage.id: \(lastMessage.id), channel.lastDisplayedMessageId: \(channel.lastDisplayedMessageId), lastMessage.incoming: \(lastMessage.incoming)")
            if channel.lastDisplayedMessageId == lastMessage.id || !lastMessage.incoming {
                lastDisplayedMessageId = 0
                logger.verbose("[ChannelViewModel] init lastDisplayedMessageId set to 0 (lastDisplayedMessageId == lastMessage.id: \(channel.lastDisplayedMessageId == lastMessage.id), incoming: \(lastMessage.incoming))")
            } else {
                lastDisplayedMessageId = channel.lastDisplayedMessageId
                logger.verbose("[ChannelViewModel] init lastDisplayedMessageId set to \(channel.lastDisplayedMessageId)")
            }
        } else {
            lastDisplayedMessageId = 0
            logger.verbose("[ChannelViewModel] init lastDisplayedMessageId set to 0 (no lastMessage)")
        }
        super.init()
        SceytChatUIKit.shared.chatClient.add(
            channelDelegate: self,
            identifier: channelDelegateIdentifier
        )
        SceytChatUIKit.shared.chatClient.add(
            delegate: self,
            identifier: clientDelegateIdentifier
        )
        event = .updateChannel

        newMessageCount = channel.newMessageCount
        newMentionCount = channel.newMentionCount
        resetUnreadMentionsIfNeeded()

        // Pre-fetch mentions if there are unread mentions
        if newMentionCount > 0 {
            Task {
                await unreadMentionsManager.refreshUnreadMentions()
                await MainActor.run { [weak self] in
                    self?.reconcileUnreadMentionsCacheAfterLoad()
                }
            }
        }

        markAsReadIfNeeded()
        subscribeToPeerPresence()
        ApplicationStateObserver()
            .didBecomeActive { [weak self] _ in
                self?.isAppActive = true
            }
            .didEnterBackground { [weak self] _ in
                self?.isAppActive = false
            }

        // Set up unread mentions manager delegate
        unreadMentionsManager.delegate = self

        if scrollToMessageId != 0 {
            scrollToRepliedMessageId = scrollToMessageId
        }
        startDatabaseObserver {}
        if chatClient.connectionState == .connected {
            loadLastMessages()
            // Already connected, so no `.connected` transition will arrive to trigger this.
            syncPinnedMessages()
        } else {
            loadLastMessagesAfterConnect = true
            // Nothing deferred to remember: `chatClient(_:didChange:error:)` sweeps on every
            // transition to `.connected`.
        }
        newMessageCount = channel.newMessageCount
        event = .updateChannel
        NotificationCenter.default
            .addObserver(
                self,
                selector: #selector(didUpdateLocalChannelNotification(_:)),
                name: .didUpdateLocalCreateChannelOnEventChannelCreate,
                object: nil)
        NotificationCenter.default
            .addObserver(
                self,
                selector: #selector(didFinishChannelsSyncNotification(_:)),
                name: .didFinishChannelsSync,
                object: nil)
        searchResult = .init(channelId: channel.id, searchFields: [])
        // Covers the case where the sync had already finished before this screen was opened
        // (so no .didFinishChannelsSync notification will fire for us).
        reconcileDirectChannelAfterSyncIfNeeded()
    }
    
    //MARK: deinit
    deinit {
        logger.verbose("ChannelViewModel deinit for channel \(channel.id)")
        channelObserver.stopObserver()
        messageObserver.stopObserver()
        // Only if it was ever started — touching the lazy var here would otherwise build
        // an FRC just to tear it down.
        if didStartPinnedMessageObserver {
            pinnedMessageObserver.stopObserver()
        }
        NotificationCenter.default.removeObserver(self)
        presenceProvider.unsubscribe(owner: self)
        SceytChatUIKit.shared.chatClient.removeDelegate(identifier: clientDelegateIdentifier)
        SceytChatUIKit.shared.chatClient.removeChannelDelegate(identifier: channelDelegateIdentifier)
        if isTyping {
            provider.channelOperator.sendEvent(ChannelEvent.stopTyping)
        }
        if isRecording {
            provider.channelOperator.sendEvent(ChannelEvent.stopRecording)
        }
        SyncService.sendPendingMarkers()
    }
    
    open func invalidateLayout() {
        for model in layoutModels.values {
            createLayoutModel(for: model.message, force: true)
        }
    }
    
    //MARK: Database observer events
    open func startDatabaseObserver(completion: @escaping () -> Void) {
        provider.deleteExpiredAutoDeleteMessages()

        messageObserver.onWillChange = { [weak self] cache, items in
            return self?.onWillChangeEvent(cache: cache, items: items)
        }
        messageObserver.onDidChange = { [weak self] in
            self?.onDidChangeEvent(isInitial: $0, items: $1, events: ($2 as? [Event]) ?? [])
        }
        
        channelObserver.onDidChange = { [weak self] in
            self?.onDidChangeChannelEvent(items: $0)
        }

        startPinnedMessageObserver()
        let initialMessageId: MessageId
        if scrollToRepliedMessageId != 0 {
            initialMessageId = scrollToRepliedMessageId
        } else if lastDisplayedMessageId == 0 {
            initialMessageId = channel.lastMessage?.id ?? MessageId(Int64.max)
        } else {
            initialMessageId = lastDisplayedMessageId
        }
        messageObserver.startObserver(
            initialMessageId: initialMessageId,
            lastMessageId: channel.lastMessage?.id ?? 0,
            fetchLimit: Int(Self.messagesFetchLimit),
            completion: completion
        )
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            try? self.channelObserver.startObserver()
            self.event = .updateChannel
        }
        let sections = messageObserver.numberOfSections
        if sections > 0 {
            let item: Int
            let row = messageObserver.numberOfItems(in: sections - 1)
            if row > 2 {
                item = row - 2
            } else if sections > 1 {
                let row = messageObserver.numberOfItems(in: sections - 2)
                item = max(0, row - 1)
            } else {
                return
            }
            if let id = messageObserver.item(at: .init(item: item, section: sections - 1))?.id {
                provider.loadNextMessages(after: id)
            }
        }
    }
    
    open func updateUserInfo(
        indexPath: IndexPath,
        message: ChatMessage,
        prevIndexPath: IndexPath?,
        prevMessage: ChatMessage?,
        nextIndexPath: IndexPath?,
        nextMessage: ChatMessage?) {
            guard !channel.isDirect
            else { return }
            if indexPath.item == 0 {
                if message.incoming {
                    layoutModel(for: message)?.showUserInfo(true)
                    if let nextMessage, let nextModel = layoutModel(for: nextMessage) {
                        if nextMessage.user.id == message.user.id {
                            nextModel.showUserInfo(false)
                        }
                    }
                }
            } else {
                if let prevMessage, let prevModel = layoutModel(for: prevMessage) {
                    // The "New messages" separator is drawn under the last displayed
                    // message, so the one right after it starts a new group and carries
                    // its sender's avatar and name even when the sender is the same.
                    // Checked from this side too: a message inserted below an anchor that
                    // is not itself part of the change would otherwise never get it.
                    if prevMessage.user.id != message.user.id || prevModel.isLastDisplayedMessage {
                        layoutModel(for: message)?.showUserInfo(true)
                    }
                }

                if let nextMessage, let nextModel = layoutModel(for: nextMessage) {
                    if nextMessage.user.id == message.user.id {
                        nextModel.showUserInfo(false)
                    }
                }
            }

            // Runs for the first message of a section as well. That branch used to return
            // early, so when the separator sat under the first message of the day (e.g. the
            // read message was later deleted and the same sender wrote again), the message
            // below the separator had its avatar taken away just above and never got it back.
            if let model = layoutModel(for: message), model.isLastDisplayedMessage {
                if let nextMessage, let nextModel = layoutModel(for: nextMessage) {
                    nextModel.showUserInfo(true)
                }
            }
        }
    
    open func onWillChangeEvent(
        cache: LazyDatabaseObserver<MessageDTO, ChatMessage>.Cache,
        items: ChangeItem
    ) -> Any? {
        
        guard !items.isEmpty
        else { return nil }
        let changeItems = items.changeItems
        func cachedMessage(_ indexPath: IndexPath) -> ChatMessage? {
            messageObserver.workingCacheItem(at: indexPath)
        }
        
        func updateUserInfo(indexPath: IndexPath, message: ChatMessage) {
            let nextIndexPath = IndexPath(item: indexPath.item + 1, section: indexPath.section)
            let prevIndexPath = IndexPath(item: indexPath.item - 1, section: indexPath.section)
            
            let prevMessage = cachedMessage(prevIndexPath)
            let nextMessage = cachedMessage(nextIndexPath)
            self.updateUserInfo(
                indexPath: indexPath,
                message: message,
                prevIndexPath: prevMessage == nil ? nil : prevIndexPath,
                prevMessage: prevMessage,
                nextIndexPath: nextMessage == nil ? nil : nextIndexPath,
                nextMessage: nextMessage
            )
        }
        
        for item in changeItems.reversed() {
            switch item {
            case let .insert(indexPath, message):
                updateUserInfo(indexPath: indexPath, message: cachedMessage(indexPath) ?? message)
            case let .move(fromIndexPath, toIndexPath, _):
                if let message = cachedMessage(fromIndexPath) {
                    updateUserInfo(indexPath: fromIndexPath, message: cachedMessage(fromIndexPath) ?? message)
                }
                if let message = cachedMessage(toIndexPath) {
                    updateUserInfo(indexPath: toIndexPath, message: cachedMessage(toIndexPath) ?? message)
                }
            case let .delete(indexPath):
                // The removed row's neighbours are now adjacent and have to be regrouped:
                // the row that took its place may start a group (or, after the same
                // sender, continue one), and the row above decides whether that one keeps
                // its avatar and name. Neither is part of this change otherwise, so
                // without this they kept the grouping they had next to the removed row
                // until something else reloaded them.
                if indexPath.item > 0 {
                    let above = IndexPath(item: indexPath.item - 1, section: indexPath.section)
                    if let message = cachedMessage(above) {
                        updateUserInfo(indexPath: above, message: message)
                    }
                }
                if let message = cachedMessage(indexPath) {
                    updateUserInfo(indexPath: indexPath, message: message)
                }
            case let .update(indexPath, message):
                updateUserInfo(indexPath: indexPath, message: message)
                break
            }
        }
        
        if var max = changeItems.last?.indexPath, max.item > 0 {
            max.item += 1
            if let message = cachedMessage(max) {
                updateUserInfo(indexPath: max, message: message)
            }
        }
        return makeEvents(cache: cache, items: items)
    }
    
    private func makeEvents(cache: LazyDatabaseObserver<MessageDTO, ChatMessage>.Cache,
                            items: ChangeItem)
    -> [Event] {
        var events = [Event]()
        @discardableResult
        func updateLayoutModel(at indexPath: IndexPath) -> Bool {
            var isUpdated = false
            if let message = messageObserver.workingCacheItem(at: indexPath),
               let model = layoutModel(for: message) {
                var updateOptions = model.updateOptions
                if updateOptions.contains(.deliveryStatus) {
                    updateOptions.remove(.deliveryStatus)
                    if !model.message.incoming {
                        events.append(.updateDeliveryStatus(model: model, indexPath: indexPath))
                    }
                }
                isUpdated = updateOptions.rawValue != 0
            }
            
            return isUpdated
        }
        
        var paths = CollectionUpdateIndexPaths(
            inserts: items.inserts,
            reloads: items.updates,
            deletes: items.deletes,
            moves: items.moves,
            sectionInserts: items.sectionInserts,
            sectionDeletes: items.sectionDeletes
        )
        var lastIndexPath: IndexPath?
        let nm = cache.count
        if nm > 0 {
            var ip = IndexPath(item: (cache.last?.count ?? 0) - 1, section: nm - 1)
            //except prev last
            if ip.item > 0 {
                ip.item -= 1
            } else if ip.section > 0 {
                ip.section -= 1
                ip.item = (cache[safe: ip.section]?.count ?? 0) - 1
            }
            lastIndexPath = ip
        }
        
        var union = [IndexPath: Bool]()
        items.inserts.forEach { indexPath in
            union[indexPath] = true
            if indexPath == .zero {
                paths.continuesOptions.insert(.top)
            } else if let lastIndexPath,
                      indexPath > lastIndexPath {
                paths.continuesOptions.insert(.bottom)
            }
            else if let lastNavigatedIndexPath,
                    indexPath > lastNavigatedIndexPath {
                paths.continuesOptions.insert(.bottom)
            }
            else {
                paths.continuesOptions.insert(.middle)
            }
            updateLayoutModel(at: indexPath)
        }
        items.updates.forEach { indexPath in
            union[indexPath] = true
            if !updateLayoutModel(at: indexPath) {
                paths.reloads.removeAll(where: { $0 == indexPath })
            }
        }
        items.deletes.forEach { indexPath in
            union[indexPath] = true
            updateLayoutModel(at: indexPath)
        }
        items.moves.forEach { fromIndexPath, toIndexPath in
            union[fromIndexPath] = true
            union[toIndexPath] = true
            updateLayoutModel(at: fromIndexPath)
            updateLayoutModel(at: toIndexPath)
        }
        var indexPaths = union.keys.sorted()
        if !indexPaths.isEmpty {
            let last = indexPaths.last!
            indexPaths.append(.init(item: last.item + 1, section: last.section))
            for indexPath in indexPaths.reversed() {
                if let message = messageObserver.workingCacheItem(at: indexPath),
                   let model = layoutModel(for: message) {
                    var prevModel: MessageLayoutModel?
                    let prevIndexPath = findPrevIndexPath(current: indexPath, cache: cache)
                    if let prevIndexPath,
                       let prevMessage = messageObserver.workingCacheItem(at: prevIndexPath) {
                        prevModel = layoutModel(for: prevMessage)
                    }
                    updateMessageContentInsets(
                        for: model,
                        at: indexPath,
                        prevModel: prevModel,
                        prevIndexPath: prevIndexPath
                    )
                }
            }
        }
        
        guard !paths.isEmpty else { return events }

        // Hand the unread anchor forward over own messages that follow the
        // marker (e.g. sent from another device and delivered by sync), so
        // the "New messages" separator stays on the first unread INCOMING
        // message. The affected cells re-render and re-measure via reloads.
        for path in advanceUnreadAnchorOverOwnMessages(cache: cache)
        where !paths.reloads.contains(path) {
            paths.reloads.append(path)
        }

        func indexPathOfLastDisplayedMessageId() -> IndexPath? {
            if lastDisplayedMessageId != 0,
               canUpdateUnreadPosition {
                for (section, items) in cache.enumerated().reversed() {
                    for (row, item) in items.enumerated().reversed() {
                        if item.id == lastDisplayedMessageId {
                            return IndexPath(item: row, section: section)
                        }
                    }
                }
            }
            return nil
        }

        if let indexPath = indexPathOfLastDisplayedMessageId() {
            events.append(.didSetUnreadIndexPath(indexPath: indexPath))
        }
        if let max = items.inserts.max() {
            let reloadIndexPathBeforeUpdate = IndexPath(item: 0, section: 0)
            let reloadIndexPathAfterUpdate = IndexPath(item: max.item + 1, section: max.section)
            if let count = cache[safe: max.section]?.count,
               count > reloadIndexPathAfterUpdate.item,
               !paths.reloads.contains(reloadIndexPathBeforeUpdate) {
                paths.reloads.append(reloadIndexPathBeforeUpdate)
                
            }
        }
        events.append(.update(paths: paths))
        
        return events
    }
    
    /// Own messages that directly follow the last-read marker — e.g. written on
    /// the Web client of the same account and delivered later by a server
    /// sync — are not "new messages" for this user. Walks the unread anchor
    /// forward over that consecutive outgoing run so the "New messages"
    /// separator (and the unread open position) sits on the boundary of the
    /// first unread INCOMING message, leaving the own messages above it as
    /// plain history. When the run reaches the newest message (nothing
    /// incoming after it), the anchor disarms entirely — mirroring `init`'s
    /// "newest message is outgoing → no unread anchor" rule.
    ///
    /// The separator's height is measured into the anchor cell, so the two
    /// affected layout models are rebuilt (the same pattern as
    /// `updateUnreadIndexIfNeeded`) and their index paths returned for the
    /// caller to reload.
    private func advanceUnreadAnchorOverOwnMessages(
        cache: LazyDatabaseObserver<MessageDTO, ChatMessage>.Cache
    ) -> [IndexPath] {
        guard lastDisplayedMessageId != 0 else { return [] }

        // The cache provides the section/item geometry; the mapped items come
        // from the observer's working cache (the same accessor the rest of
        // this pipeline uses).
        func message(at path: IndexPath) -> ChatMessage? {
            messageObserver.workingCacheItem(at: path)
        }
        func itemCount(in section: Int) -> Int {
            cache[safe: section]?.count ?? 0
        }
        func next(after path: IndexPath) -> IndexPath? {
            if path.item + 1 < itemCount(in: path.section) {
                return IndexPath(item: path.item + 1, section: path.section)
            }
            var section = path.section + 1
            while section < cache.count {
                if itemCount(in: section) > 0 {
                    return IndexPath(item: 0, section: section)
                }
                section += 1
            }
            return nil
        }

        // Locate the current anchor in the (post-update) cache.
        var anchorPath: IndexPath?
        outer: for section in stride(from: cache.count - 1, through: 0, by: -1) {
            for row in stride(from: itemCount(in: section) - 1, through: 0, by: -1) {
                let path = IndexPath(item: row, section: section)
                if message(at: path)?.id == lastDisplayedMessageId {
                    anchorPath = path
                    break outer
                }
            }
        }
        guard let startPath = anchorPath else { return [] }

        // Walk the consecutive outgoing run that follows the anchor.
        var runEnd: (path: IndexPath, id: MessageId)?
        var cursor = next(after: startPath)
        while let path = cursor, let item = message(at: path), !item.incoming {
            runEnd = (path, item.id)
            cursor = next(after: path)
        }
        guard let runEnd else { return [] }

        let oldId = lastDisplayedMessageId
        // A run that reaches the newest message leaves nothing unread below
        // it — disarm rather than parking the separator under the last own
        // message.
        lastDisplayedMessageId = cursor == nil ? 0 : runEnd.id

        // Rebuild the models whose separator flag (and with it the measured
        // cell height) changed, restoring their grouping insets.
        var reloadPaths: [IndexPath] = []
        for (id, path) in [(oldId, startPath), (lastDisplayedMessageId, runEnd.path)]
        where id != 0 {
            guard let msg = message(at: path) else { continue }
            let model = Components.messageLayoutModel.init(
                channel: channel,
                message: msg,
                lastDisplayedMessageId: lastDisplayedMessageId,
                appearance: MessageCell.appearance)
            layoutModels[.init(message: msg)] = model
            let prevIndexPath = findPrevIndexPath(current: path, cache: cache)
            var prevModel: MessageLayoutModel?
            if let prevIndexPath, let prevMessage = message(at: prevIndexPath) {
                prevModel = layoutModel(for: prevMessage)
            }
            updateMessageContentInsets(
                for: model,
                at: path,
                prevModel: prevModel,
                prevIndexPath: prevIndexPath)
            reloadPaths.append(path)
        }
        return reloadPaths
    }

    open func needsToScrollAtIndexPath(
        items: ChangeItem
    ) -> (IndexPath, MessageId)? {
        
        func indexPath(
            of messageId: MessageId,
            items: ChangeItem
        ) -> IndexPath? {
            guard messageId != 0 else { return nil }
            let indexPath = items.changeItems
                .first(where: { $0.item?.id ==  messageId })?
                .indexPath
            if let indexPath {
                return indexPath
            } else {
                let indexPath = messageObserver.indexPath { $0.id == messageId }
                return indexPath
            }
        }
        
        if self.isSearching,
           let indexPath = indexPath(of: scrollToMessageIdIfSearching, items: items) {
            return (indexPath, scrollToMessageIdIfSearching)
        } else if let indexPath = indexPath(of: scrollToUnreadMentionMessageId, items: items) {
            return (indexPath, scrollToUnreadMentionMessageId)
        } else if let indexPath = indexPath(of: scrollToRepliedMessageId, items: items) {
            return (indexPath, scrollToRepliedMessageId)
        }
        return nil
    }
    
    private func updateStateAfterChangeEvent(for indexPath: IndexPath?) {
        if isSearching {
            if let indexPath {
                updateLastNavigatedIndexPath(indexPath: indexPath)
            }
            scrollToMessageIdIfSearching = 0
            searchDirection = .none
            isSearchResultsLoading = false
            isRestartingMessageObserver = .none
        } else {
            if let indexPath {
                updateLastNavigatedIndexPath(indexPath: indexPath)
            }
            resetStateAfterChangeEvent()
        }
    }
    
    private func resetStateAfterChangeEvent() {
        // The delay keeps the target armed while the landing's highlight plays out.
        // It belongs to *this* landing only: a navigation armed inside the second must
        // not have its fresh target wiped by the previous one's timer — that left the
        // restart's initial change event with nothing to scroll to.
        let generation = navigationGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                guard self.navigationGeneration == generation else { return }
                self.scrollToRepliedMessageId = 0
                self.scrollToUnreadMentionMessageId = 0
                self.isRestartingMessageObserver = .none
            }
    }
    
    open func scrollToItemIfNeeded(items: ChangeItem) {
        if let (indexPath, mid) = needsToScrollAtIndexPath(items: items) {
            updateStateAfterChangeEvent(for: indexPath)
            
            // Check if this is an unread mention navigation
            let isUnreadMentionNavigation = scrollToUnreadMentionMessageId == mid
            
            if isSearching {
                updateLastNavigatedIndexPath(indexPath: indexPath)
                scrollToMessageIdIfSearching = 0
                searchDirection = .none
                isSearchResultsLoading = false
                isRestartingMessageObserver = .none
            } else {
                isRestartingMessageObserver = .none
            }

            scroll(to: indexPath, messageId: mid)
            scrollToRepliedMessageId = 0
            
            // Mark mention as navigated only after successful scroll
            if isUnreadMentionNavigation {
                handleMentionNavigated(messageId: mid)
            }
        }
    }

    open func onDidChangeEvent(
        isInitial: Bool,
        items: ChangeItem,
        events: [Event]) {
            var needToScroll = true
            defer {
                if needToScroll {
                    scrollToItemIfNeeded(items: items)
                }
            }

            if isInitial {
                markInitialMessagesLoaded()
                // The unread ("New messages") anchor is a ONE-SHOT open position.
                // The observer also restarts mid-session — `createAndSendUserMessage`
                // rebuilds the window whenever the cached tail lags behind
                // `channel.lastMessage`, which rapid receive/ACK traffic makes
                // routine — and that restart's first change event arrives as
                // `isInitial` again. Re-using `lastDisplayedMessageId` then yanks
                // a user who is already reading at the bottom back to the
                // separator, drifting further with every message below it.
                // Replied/mention targets stay per-navigation: they are re-armed
                // explicitly each time.
                let unreadAnchorMessageId = didEmitUnreadAnchorScroll ? 0 : lastDisplayedMessageId
                let messageId = scrollToRepliedMessageId != 0 ? scrollToRepliedMessageId :
                               scrollToUnreadMentionMessageId != 0 ? scrollToUnreadMentionMessageId : unreadAnchorMessageId
                let batchIds = items.changeItems.compactMap { $0.item?.id }
                if messageId != 0,
                   let indexPath = items.changeItems
                    .first(where: {$0.item?.id == messageId})?
                    .indexPath {
                    needToScroll = false
                    let animated = scrollToUnreadMentionMessageId != 0
                    if scrollToRepliedMessageId == 0, scrollToUnreadMentionMessageId == 0 {
                        didEmitUnreadAnchorScroll = true
                    }
                    event = .reloadDataAndScroll(indexPath: indexPath, animated: animated, pos: .centeredVertically)
                    hasConsumedInitialSnapshot = true

                    // Mark mention as navigated if this is an unread mention
                    if scrollToUnreadMentionMessageId == messageId {
                        handleMentionNavigated(messageId: messageId)
                    }

                    resetStateAfterChangeEvent()
                } else {
                    if let (indexPath, messageId) = needsToScrollAtIndexPath(items: items) {
                        switch searchDirection {
                        case .next:
                            event = .reloadDataAndScroll(indexPath: indexPath, animated: false, pos: .top)
                        case .prev:
                            event = .reloadDataAndScroll(indexPath: indexPath, animated: false, pos: .bottom)
                        case .none:
                            break
                        }
                        event = .scrollAndSelect(indexPath: indexPath, messageId: messageId, mode: nil)
                        hasConsumedInitialSnapshot = true
                        resetStateAfterChangeEvent()
                        needToScroll = false
                    } else if isRestartingMessageObserver == .reloadToLatestState {
                        // A deliberate jump-to-latest restart (the scroll-down
                        // far-jump rebuilds the window on the newest tail):
                        // landing at the bottom is the point.
                        event = .reloadDataAndScrollToBottom
                    } else if !hasConsumedInitialSnapshot {
                        // The genuine first render with no scroll anchor.
                        // Publish exactly today's pair: both events reach the
                        // synchronous sink (the VC renders on the first,
                        // toggles the empty state on the second);
                        // `.showNoMessage` must stay LAST because the
                        // pre-subscription `@Published` replay keeps only the
                        // final value (see the reconcile note where the VC
                        // subscribes to `$event`).
                        hasConsumedInitialSnapshot = true
                        event = .reloadDataAndScrollToBottom
                        if isInitialLoad {
                            event = .showNoMessage
                            isInitialLoad = false
                        }
                    } else {
                        // A mid-session observer restart with no scroll target:
                        // the send path's tail-lag rebuild, a sync's window
                        // recalculation, or the channel-reconciliation observer
                        // swap. The user may be reading anywhere — reload the
                        // data but leave the viewport where it is.
                        event = .reloadDataAndKeepPosition
                    }
                }
                return
            }
            if numberOfSections == 0 {
                event = .showNoMessage
            }
            
            switch isRestartingMessageObserver {
            case .none:
                break
            case .reload:
                event = .reloadData
                return
            case .reloadToLatestState:
                event = .reloadDataAndScrollToBottom
                return
            case .reloadAndSelect:
                if let (indexPath, mid) = needsToScrollAtIndexPath(items: items) {
                    needToScroll = false
                    event = .reloadDataAndSelect(indexPath: indexPath, messageId: mid)
                    updateStateAfterChangeEvent(for: indexPath)
                } else {
                    event = .reloadData
                }
                return
            }
            
            if isAppActive {
                events.forEach {
                    event = $0
                }
            } else {
                let unread = events.filter {
                    switch $0 {
                    case .didSetUnreadIndexPath:
                        return true
                    default:
                        return false
                    }
                }.first
                if case .didSetUnreadIndexPath(let indexPath) = unread {
                    event = .reloadDataAndScroll(indexPath: indexPath, animated: false, pos: .top)
                    return
                }
                if let max = items.inserts.max(),
                   messageObserver.numberOfSections - 1 == max.section,
                   messageObserver.numberOfItems(in: max.section) - 1 == max.item {
                    event = .reloadDataAndScrollToBottom
                } else {
                    event = .reloadData
                }
            }
        }
    
    open func onDidChangeChannelEvent(items: DBChangeItemPaths) {
        let channels: [ChatChannel]? = items.items()
        guard let ch = channels?.first(where: { $0.id == channel.id })
        else { return }
        if !channel.unSynched,
           channel.userRole != nil,
           ch.userRole == nil {
            event = .close
        }
        if newMessageCount != ch.newMessageCount {
            newMessageCount = ch.newMessageCount
        }
        if isUpdateForView(channel: ch) {
            channel = ch
            event = .updateChannel
        } else {
            channel = ch
        }
    }
    
    open func updateMessageContentInsets(
        for model: MessageLayoutModel,
        at indexPath: IndexPath,
        prevModel: MessageLayoutModel?,
        prevIndexPath: IndexPath?) {
            var contentInsets: UIEdgeInsets = .zero
            if indexPath.item > 0,
               let prevModel {
                if prevModel.isSystemMessage || model.isSystemMessage {
                    contentInsets.top = Layouts.systemMessageSpacing
                } else if model.message.incoming == prevModel.message.incoming {
                    contentInsets.top = Layouts.sameSenderSpacing
                } else {
                    contentInsets.top = Layouts.differentSenderSpacing
                }
            } else if indexPath.item == 0 {
                contentInsets.top = Layouts.firstMessageSpacing
            }
            model.contentInsets = contentInsets
        }
    
    //MARK: Models
    open var numberOfSections: Int {
        messageObserver.numberOfSections
    }
    
    open func numberOfMessages(in section: Int) -> Int {
        messageObserver.numberOfItems(in: section)
    }

    /// Identifier for the section at `section`, derived from
    /// `LazyMessagesObserver`'s `sectionNameKeyPath`
    /// (currently `MessageDTO.daySectionIdentifier`). Used by the view layer
    /// for diff-based snapshot reconciliation — sections that compare equal
    /// across snapshots are treated as the same section, even if their index
    /// changed. Falls back to the section index when the observer hasn't
    /// populated the section yet (a transient state during inserts).
    open func sectionName(at section: Int) -> AnyHashable {
        messageObserver.sectionName(at: section) ?? AnyHashable(section)
    }
    
    open func isLastMessage(at indexPath: IndexPath) -> Bool {
        messageObserver.item(at: indexPath)?.id == channel.lastMessage?.id
    }
    
    @discardableResult
    open func createLayoutModels(at indexPaths: [IndexPath]) -> [MessageLayoutModel] {
        var models = [MessageLayoutModel]()
        for indexPath in indexPaths {
            guard let message = message(at: indexPath)
            else {
                logger.error("[MEESS] not found :CLM: \(indexPaths)")
                continue
            }
            guard layoutModels[.init(message: message)] == nil
            else {
                logger.error("[MEESS] not found :CLM: key \(indexPaths), ms: \(message)")
                continue
            }

            let model = createLayoutModel(for: message)
            models.append(model)
            layoutModels[.init(message: message)] = model
        }
        return models
    }
    
    @discardableResult
    open func createLayoutModel(for message: ChatMessage, force: Bool = false) -> MessageLayoutModel {
        if let model = layoutModels[.init(message: message)] {
            model.update(channel: channel, message: message, force: force)
            updateLinkPreviewsForLayoutModelIfNeeded(model: model)
            return model
        }
        let model = Components.messageLayoutModel
            .init(
                channel: channel,
                message: message,
                lastDisplayedMessageId: lastDisplayedMessageId,
                appearance: MessageCell.appearance)
        layoutModels[.init(message: message)] = model
        updateLinkPreviewsForLayoutModelIfNeeded(model: model)
        return model
    }
    
    open func canSelectMessage(at indexPath: IndexPath) -> Bool {
        if isEditing, let message = message(at: indexPath), message.state != .deleted {
            return true
        }
        return false
    }
    
    open func message(at indexPath: IndexPath) -> ChatMessage? {
        if let message = messageObserver.item(at: indexPath) {
            return message
        }
        if let message = messageObserver.itemFromPrevCache(at: indexPath) {
            return message
        }
        logger.error("[MEESS] not found :M: \(indexPath)")
        return nil
    }
    
    open func indexPaths(for messages: [ChatMessage]) -> [MessageId: IndexPath] {
        var indexPaths = [MessageId: IndexPath]()
        var group = [Int64: ChatMessage]()
        for message in messages {
            let id = message.id == 0 ? message.tid : Int64(message.id)
            group[id] = message
        }
        messageObserver.forEach { ip, message in
            let id = message.id == 0 ? message.tid : Int64(message.id)
            if let m = group[id] {
                indexPaths[m.id] = ip
                group[id] = nil
            }
            return group.isEmpty
        }
        return indexPaths
    }
    
    open func layoutModel(at indexPath: IndexPath) -> MessageLayoutModel? {
        guard let message = message(at: indexPath)
        else {
            logger.error("[MEESS] not found :LM: \(indexPath)")
            return nil
        }
        return layoutModel(for: message)
    }
    
    open func layoutModel(for message: ChatMessage) -> MessageLayoutModel? {
        if let model = layoutModels[.init(message: message)] {
            return model
        }
        return nil
    }
    
    open func layoutModel(for messageId: MessageId) -> MessageLayoutModel? {
        if let model = layoutModels[.init(messageId: messageId)] {
            return model
        }
        return nil
    }
    
    //MARK: Unread message index updater
    open func updateUnreadIndexIfNeeded(message: ChatMessage) {
        guard !isAppActive,
              lastDisplayedMessageId == 0
        else { return }
        let section = messageObserver.numberOfSections - 1
        let row = messageObserver.numberOfItems(in: section) - 1
        var lastMessage: ChatMessage?
        if section >= 0, row >= 0 {
            let indexPath = IndexPath(item: row, section: section)
            lastMessage = messageObserver.item(at: indexPath)
        }
        guard let lastMessage,
              message.id > lastMessage.id,
              message.incoming
        else { return }
        
        lastDisplayedMessageId = lastMessage.id
        
        let model = Components.messageLayoutModel
            .init(
                channel: channel,
                message: lastMessage,
                lastDisplayedMessageId: lastDisplayedMessageId,
                appearance: MessageCell.appearance)
        
        layoutModels[.init(message: lastMessage)] = model
    }
    
    //MARK: Typing
    
    private var lastStartTypingSentAt: Date?

    open var isTyping = false {
        didSet {
            guard !channel.unSynched else { return }
            if isTyping {
                // The receiving side hides the typing indicator 3 seconds after the
                // last startTyping event (see handleChannel(_:didStartTyping:)), so
                // startTyping acts as a keepalive: re-send it at most every 2 seconds
                // while typing continues, not on every text change (a single QuickType
                // suggestion tap alone produces two changes: the word and the space).
                if oldValue,
                   let lastSentAt = lastStartTypingSentAt,
                   Date().timeIntervalSince(lastSentAt) < 2 {
                    return
                }
                lastStartTypingSentAt = Date()
                provider.channelOperator.sendEvent(ChannelEvent.startTyping)
            } else {
                guard oldValue else { return }
                lastStartTypingSentAt = nil
                provider.channelOperator.sendEvent(ChannelEvent.stopTyping)
            }
        }
    }
    
    //MARK: Recording audio
    open var isRecording = false {
        didSet {
            guard !channel.unSynched else { return }
            isRecording ? provider.channelOperator.sendEvent(ChannelEvent.startRecording) : provider.channelOperator.sendEvent(ChannelEvent.stopRecording)
        }
    }
    
    //MARK: load messages
    
    open func calculateMessageFetchOffset(
        messageId: MessageId = 0,
        fetchLimit: UInt = ChannelViewModel.messagesFetchLimit) -> Int {
            var fetchOffset: Int
            if messageId == 0 {
                fetchOffset = messageObserver.totalCountOfItems() - Int(fetchLimit)
            } else {
                let beforePredicate = messageObserver.defaultFetchPredicate
                    .and(predicate: .init(format: "id < %lld", messageId))
                let beforeCount = messageObserver.totalCountOfItems(predicate: beforePredicate)
                fetchOffset = beforeCount
                let afterCount = messageObserver
                    .totalCountOfItems(predicate: messageObserver.defaultFetchPredicate) - fetchOffset
                if  afterCount < fetchLimit {
                    fetchOffset -= Int(fetchLimit) - afterCount
                }
            }
            return max(fetchOffset, 0)
        }
    
    open func loadLastMessages() {
        if isUnsubscribedChannel {
            loadPrevMessages(before: MessageId(Int64.max))
        } else if scrollToRepliedMessageId != 0 {
            provider.loadNearMessages(near: scrollToRepliedMessageId)
        } else {
            if isThread || channel.lastMessage?.incoming == false || lastDisplayedMessageId == 0 {
                logger.info("ChannelViewModel loadLastMessages (prev) channel id: \(channel.id), lastMessage id \(channel.lastMessage?.id as Any)")
                let before = isInitialLoad ? MessageId(Int64.max) : channel.lastMessage?.id ?? MessageId(Int64.max)
                provider.loadPrevMessages(before: before)
            } else {
                logger.info("ChannelViewModel loadLastMessages (near) channel id: \(channel.id), lastDisplayedMessageId \(lastDisplayedMessageId)")
                provider.loadNearMessages(near: lastDisplayedMessageId)
            }
        }
    }
    
    open func loadPrevMessages(
        beforeMessageAt indexPath: IndexPath
    ) {
        guard let message = message(at: indexPath)
        else { return }
        loadPrevMessages(before: message.id)
    }
    
    open func loadNextMessages(
        afterMessageAt indexPath: IndexPath
    ) {
        guard let message = message(at: indexPath)
        else { return }
        if message.id == 0 {
            loadPrevMessages(before: MessageId(Int64.max))
        } else {
            loadNextMessages(after: message.id)
        }
    }
    
    open func loadPrevMessages(
        before messageId: MessageId
    ) {
        guard !isFetchingData,
              ((lastLoadPrevMessageId != messageId && messageId != 0) || messageId == 0)
        else {
            return
        }
        lastLoadPrevMessageId = messageId
        isFetchingData = true

        DispatchQueue.main
            .asyncAfter(deadline: .now() + 1)
        {[weak self] in
            self?.resetFetchState()
        }

        // Local DB load drives the UI throttle. Cleared as soon as the observer settles,
        // independent of provider response — so fast scrolls can chain through cached pages.
        fetchPrevMessagesFromDB(before: messageId) { [weak self] in
            guard let self else { return }
            resetFetchState()
            event = .pumpPrevPagination
        }

        logger.info("ChannelViewModel loadPrevMessages channel id: \(channel.id), before messageId: \(messageId)")
        provider.loadPrevMessages(
            before: messageId
        ) { [weak self] error in
            guard let self else { return }
            isFetchingData = false
            markInitialMessagesLoaded()
            event = .providerFinishedPrevPagination(beforeMessageId: messageId)
        }
    }

    private func markInitialMessagesLoaded() {
        guard !hasLoadedInitialMessages else { return }
        hasLoadedInitialMessages = true
        event = .showNoMessage
    }

    open func fetchPrevMessagesFromDB(before messageId: MessageId, done: (() -> Void)? = nil) {
        messageObserver.updatePredicateForPrevMessages(currentMessageId: messageId) { [weak self] result in
            guard let self, result else {
                done?()
                return
            }
            messageObserver.loadPrev(before: messageId, done: done)
        }
    }

    open func loadNextMessages(
        after messageId: MessageId
    ) {
        guard !isFetchingData,
              lastLoadNextMessageId != messageId
        else {
            return
        }
        lastLoadNextMessageId = messageId
        isFetchingData = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.resetFetchState()
        }
        func fetchNext() {
            messageObserver.updatePredicateForNextMessages(currentMessageId: messageId) {[weak self] result in
                guard let self else { return }
                if result {
                    messageObserver.loadNext(after: messageId)
                }
            }
        }
        fetchNext()

        logger.info("ChannelViewModel loadNextMessages channel id: \(channel.id), after messageId: \(messageId)")
        provider.loadNextMessages(
            after: messageId
        ) { [weak self] error in
            fetchNext()
            self?.resetFetchState()
            logger.errorIfNotNil(error, "on loadNextMessages")
        }

    }
    
    open func fetchNearMessages(at indexPath: IndexPath) {
        guard let message = message(at: indexPath) else { return }
        fetchNearMessages(at: message.id)
    }
    
    open func fetchNearMessages(at messageId: MessageId) {
        guard !isFetchingData,
              lastLoadNearMessageId != messageId
        else { return }
        lastLoadNearMessageId = messageId
        isFetchingData = true
        messageObserver.loadNear(at: messageId) { [weak self] _ in
            self?.isFetchingData = false
            
        }
    }
    
    open func loadNearMessages(
        messageId: MessageId
    ) {
        provider.loadNearMessages(
            query: provider.makeQuery(),
            near: messageId
        )
    }
    
    open func loadNearMessagesOfSearchMessage(
        id: MessageId,
        completion: ((Error?) -> Void)? = nil
    ) {
        if chatClient.connectionState == .connected {
            provider.loadNearMessages(near: id) { [weak self] _, error in
                if error == nil {
                    self?.messageObserver.restartToNear(at: id)
                }
                completion?(error)
            }
        } else {
            completion?(SceytChatError.notConnect)
        }
    }
    
    /// Fetches the page around `id` from the server and stores it. Load only: it always
    /// completes and never re-anchors the observer — that is `findReplayedMessage`'s
    /// decision, taken once and only if the jump is still the one the user wants.
    open func loadNearMessagesOfRepliedMessage(
        id: MessageId,
        completion: (([Message]?, Error?) -> Void)? = nil
    ) {
        #if DEBUG
        if let delayMs = SceytChatUIKit.uiTestNearLoadCompletesLocallyDelayMs,
           chatClient.connectionState != .connected {
            completeNearLoadLocallyForUITests(near: id, afterMs: delayMs, completion: completion)
            return
        }
        #endif
        guard chatClient.connectionState == .connected else {
            completion?(nil, SceytChatError.notConnect)
            return
        }
        provider.loadNearMessages(near: id) { messages, error in
            completion?(messages, error)
        }
    }
    
    #if DEBUG
    /// See `SceytChatUIKit.uiTestNearLoadCompletesLocallyDelayMs`.
    private static var uiTestNearLoadInFlight = false

    private func completeNearLoadLocallyForUITests(
        near id: MessageId,
        afterMs delayMs: Int,
        completion: (([Message]?, Error?) -> Void)?
    ) {
        guard !Self.uiTestNearLoadInFlight else {
            completion?(nil, NSError(domain: "com.sceytchat.sdk",
                                     code: SceytChatError.sdkQueryInProgressCode))
            return
        }
        Self.uiTestNearLoadInFlight = true
        let channelId = channel.id
        let limit = Int(provider.queryLimit)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
            guard let self else { return }
            self.provider.database.read { context -> [MessageId] in
                let request = NSFetchRequest<MessageDTO>(entityName: "MessageDTO")
                request.predicate = NSPredicate(format: "channelId == %lld", channelId)
                request.sortDescriptors = [NSSortDescriptor(key: "id", ascending: true)]
                let ids = try context.fetch(request).map { MessageId($0.id) }
                guard let index = ids.firstIndex(of: id) else { return [] }
                let lower = max(0, index - limit / 2)
                let upper = min(ids.count, lower + limit)
                return Array(ids[lower..<upper])
            } completion: { [weak self] result in
                guard let self else { return }
                let ids = (try? result.get()) ?? []
                let finish = {
                    Self.uiTestNearLoadInFlight = false
                    completion?(ids.map { Message.Builder().id($0).build() }, nil)
                }
                guard let start = ids.first, let end = ids.last else {
                    finish()
                    return
                }
                self.provider.database.performWriteTask {
                    $0.updateRanges(startMessageId: start, endMessageId: end,
                                    triggerMessage: id, channelId: channelId)
                } completion: { _ in
                    DispatchQueue.main.async(execute: finish)
                }
            }
        }
    }
    #endif

    open func loadNearMessagesOfUnreadMention(
        id: MessageId,
        completion: ((Error?) -> Void)? = nil
    ) {
        if chatClient.connectionState == .connected {
            provider.loadNearMessages(near: id) { [weak self] _, error in
                if error == nil {
                    self?.messageObserver.restartToNear(at: id)
                }
                completion?(error)
            }
        } else {
            completion?(SceytChatError.notConnect)
        }
    }
    
    open func resetToInitialStateIfNeeded() -> Bool {
        guard let lastMessage = channel.lastMessage
        else { return false }
        // Already in the fresh-open state: unbounded (default) predicate and the
        // latest message present in the loaded window — a plain scroll is enough.
        // Checking the cache alone is not sufficient: after a jump-to-message the
        // observer may hold a range predicate whose window happens to end at the
        // last message, while paging offsets and inserts stay range-bound.
        if messageObserver.fetchPredicate == messageObserver.defaultFetchPredicate,
           messageObserver.lastItem?.id == lastMessage.id {
            return false
        }
        // Clear every pending scroll anchor before restarting, otherwise the
        // restart's initial change event redirects the scroll to the unread
        // separator / replied message instead of the last message.
        resetScrollState()
        // The deferred tail re-align below belongs to this jump-to-latest only; a reply
        // jump armed while the tail page is loading must not be yanked to the bottom.
        let generation = navigationGeneration
        if lastDisplayedMessageId != 0 {
            // Layout models capture the separator at creation; drop this one so it
            // is rebuilt without it, like on a fresh open of a fully read channel.
            layoutModels[.init(messageId: lastDisplayedMessageId)] = nil
            lastDisplayedMessageId = 0
        }
        isRestartingMessageObserver = .reloadToLatestState
        // Rebuild the same window a fresh open computes for a channel opened at
        // the bottom: the last `messagesFetchLimit` messages under the default
        // predicate. The offset must be counted against the default predicate —
        // the currently active one may still be a range predicate.
        let offset = messageObserver.calculateMessageFetchOffset(
            predicate: messageObserver.defaultFetchPredicate,
            messageId: lastMessage.id,
            fetchLimit: Int(Self.messagesFetchLimit),
            direction: .prev
        )
        messageObserver
            .restartObserver(fetchPredicate: messageObserver.defaultFetchPredicate,
                             offset: offset)
        { [weak self] in
            self?.isRestartingMessageObserver = .none
        }
        // Re-anchor the load-ranges table at the channel tail, exactly like a
        // fresh open does via loadLastMessages(). Scroll-up paging derives its
        // predicates from these ranges (updatePredicateForPrevMessages): a top
        // message that no range covers makes fetchPrevMessagesFromDB bail and
        // kills paging. The DB tail shown by the restart above can contain such
        // rows — messages stored by sync, which never records ranges — so once
        // the latest server page is stored and the tail range exists, re-align
        // the window onto those freshly covered rows.
        if chatClient.connectionState == .connected {
            provider.loadPrevMessages(before: MessageId(Int64.max)) { [weak self] error in
                guard let self else { return }
                if let error {
                    logger.info("[BugFix][RESET] tail anchor loadPrevMessages(before: max) FAILED: \(error)")
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard self.navigationGeneration == generation else {
                        logger.info("[BugFix][RESET] tail re-align skipped — a newer navigation (#\(self.navigationGeneration)) is armed")
                        return
                    }
                    self.isRestartingMessageObserver = .reloadToLatestState
                    // messageId 0 → totalCount(default) - fetchLimit: the tail
                    // window, recounted after the page was inserted.
                    let offset = self.messageObserver.calculateMessageFetchOffset(
                        predicate: self.messageObserver.defaultFetchPredicate,
                        messageId: 0,
                        fetchLimit: Int(Self.messagesFetchLimit),
                        direction: .prev
                    )
                    logger.info("[BugFix][RESET] tail anchor stored, re-aligning window, offset: \(offset)")
                    self.messageObserver
                        .restartObserver(fetchPredicate: self.messageObserver.defaultFetchPredicate,
                                         offset: offset)
                    { [weak self] in
                        self?.isRestartingMessageObserver = .none
                    }
                }
            }
        } else {
            logger.info("[BugFix][RESET] not connected — tail anchor deferred to reconnect")
            loadLastMessagesAfterConnect = true
        }
        refreshChannel()
        return true
    }
    
    open func resetScrollState() {
        scrollToMessageIdIfSearching = 0
        scrollToRepliedMessageId = 0
        scrollToUnreadMentionMessageId = 0
        searchDirection = .none
        // A deferred jump is the user's intent from before this reset; it dies with it.
        pendingReplyJumpMessageId = 0
        bumpNavigationGeneration(reason: "resetScrollState")
    }
    
    private func resetFetchState() {
        lastLoadPrevMessageId = 0
        isFetchingData = false
    }
    
    open func updateLastNavigatedIndexPath(indexPath: IndexPath?) {
        lastNavigatedIndexPath = indexPath
    }

    /// Marks every in-flight navigation stage as superseded. Returns the new generation
    /// for the caller to capture and compare against later.
    @discardableResult
    private func bumpNavigationGeneration(reason: String) -> Int {
        navigationGeneration += 1
        return navigationGeneration
    }

    /// Arms a reply/pin jump to `messageId`. The mention target is dropped at the same
    /// time: `needsToScrollAtIndexPath` prefers it over the replied one, and now that a
    /// superseded delayed reset no longer wipes it, a stale mention would win the landing.
    @discardableResult
    private func armRepliedNavigation(_ messageId: MessageId) -> Int {
        scrollToUnreadMentionMessageId = 0
        scrollToRepliedMessageId = messageId
        return bumpNavigationGeneration(reason: "reply → \(messageId)")
    }

    /// Starts the reply jump that was parked behind the single-flight near-load, if any.
    private func drainPendingReplyJumpIfNeeded() {
        guard pendingReplyJumpMessageId != 0 else { return }
        let next = pendingReplyJumpMessageId
        pendingReplyJumpMessageId = 0
        findReplayedMessage(messageId: next)
    }

    /// Drops a reply jump that is still loading, so it can never land after the user
    /// has moved on — the view controller calls this on its paths that scroll the list
    /// without going through a navigation here (the cached return to a reply, and a
    /// jump to the tail that needs no restart). Search and mention state is left alone.
    open func cancelPendingReplyNavigation() {
        scrollToRepliedMessageId = 0
        pendingReplyJumpMessageId = 0
        bumpNavigationGeneration(reason: "cancel")
    }

    //MARK: mark messages
    
    
    open func markMessage(as marker: DefaultMarker, indexPaths: [IndexPath]) {
        let messages = indexPaths.compactMap {
            message(at: $0)
        }
        if marker == .displayed {
            markMessageAsDisplayed(messages)
        } else {
            markMessages(messages, as: marker)
        }
    }

    open func markMessages( _ messages: [ChatMessage], as marker: DefaultMarker) {
        if marker == .displayed {
            deductDisplayedUnreadMentions(messages)
        }
        guard !markMessagesTaskStarted,
                !messages.isEmpty
        else {
            return
        }

        markMessagesTaskStarted = true

        // Capture currentUserId before dispatching to background queue to avoid thread safety issues
        let currentUserId = SceytChatUIKit.shared.currentUserId

        markMessagesQueue.async { [weak self] in
            guard let self else { return }
            let ids: [MessageId] = messages.compactMap { m in
                guard m.incoming else { return nil }
                if m.userMarkers?.contains(where: { $0.user?.id == currentUserId && $0.name == marker.rawValue }) == true {
                    return nil
                }
                return m.id
            }
            guard !ids.isEmpty
            else {
                markMessagesTaskStarted = false
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isUnreadMentionsCacheLoaded else { return }
                    self.newMentionCount = UInt64(self.unreadMentionsManager.remainingUnreadMentionsCount)
                }
                return
            }

            self.messageMarkerProvider.markMessages(
                ids: ids,
                markerName: marker.rawValue)
            {[weak self] error in
                self?.markMessagesTaskStarted = false

                if error == nil {
                    self?.updateMentionCountAfterMarkingDisplayed(messages: messages)
                }
            }
        }
    }
    
    open func markMessageAsDisplayed(_ messages: [ChatMessage]) {
        deductDisplayedUnreadMentions(messages)
        guard !markMessagesTaskStarted,
                !messages.isEmpty
        else {
            return
        }

        // Capture currentUserId before dispatching to background queue to avoid thread safety issues
        let currentUserId = SceytChatUIKit.shared.currentUserId

        markMessagesQueue.async { [weak self] in
            guard let self
            else { return }

            let ids: [MessageId] = messages.compactMap { m in
                guard m.incoming else { return nil }
                if m.userMarkers?.contains(where: { $0.user?.id == currentUserId && $0.name == DefaultMarker.displayed.rawValue }) == true {
                    return nil
                }
                return m.id
            }

            guard let maxId = ids.max(), self.lasMarkDisplayedMessageId != maxId
            else {
                markMessagesTaskStarted = false
                return
            }
            self.lasMarkDisplayedMessageId = maxId

            self.messageMarkerProvider.markMessages(
                ids: ids,
                markerName: DefaultMarker.displayed.rawValue)
            {[weak self] error in
                self?.markMessagesTaskStarted = false

                // If marking was successful, update mention count
                if error == nil {
                    self?.updateMentionCountAfterMarkingDisplayed(messages: messages)
                }
            }
        }
    }

    open func markChannelAs(read: Bool) {
        guard channel.unread == read
        else { return }
        channelProvider
            .markAs(read: read)
    }
    
    open func markChannelAsDisplayed() {
        channelProvider
            .markAs(read: true)
        if let id = channel.lastMessage?.id {
            provider.markMessagesAsDisplayed(ids: [id])
        }
    }
    
    //MARK: Send message
    /// Creates a base `Message.Builder` configured from the given `UserSendMessage`.
    /// Override or call this to customize message creation logic (e.g., hardcode flags for certain actions).
    /// - Important: This method only sets base properties; attachment/body handling stays in `createAndSendUserMessage`.
    open func makeBaseMessageBuilder(for userMessage: UserSendMessage) -> Message.Builder {
        let builder = Message.Builder()
            .type(userMessage.type)

        switch userMessage.action {
        case let .edit(message):
            // Preserve ids for edit flow
            builder.id(message.id)
            builder.tid(Int(message.tid))
            // Keep the original mention behavior during edit
            builder.disableMentionsCount(message.disableMentionsCount)
        case let .reply(message):
            // Configure reply linkage
            builder.parentMessageId(message.id)
            builder.disableMentionsCount(message.disableMentionsCount)
        case let .forward(message):
            // Hardcode mention disabling for forwarded messages as requested
            builder.disableMentionsCount(message.disableMentionsCount)
        case .send:
            break
        }

        // Thread context
        if isThread, let threadMessage {
            builder.parentMessageId(threadMessage.id)
            builder.replyInThread(true)
        }

        // Common metadata/mentions
        if let metadata = userMessage.metadata {
            builder.metadata(metadata)
        }
        if let mentionUsers = userMessage.mentionUsers {
            builder.mentionUserIds(mentionUsers.map { $0.id })
        }

        // Body attributes are part of the base builder since they are agnostic to attachments
        if let bodyAttributes = userMessage.bodyAttributes {
            builder.bodyAttributes(bodyAttributes.map { .init(offset: $0.offset, length: $0.length, type: $0.type.rawValue, metadata: $0.metadata) })
        }

        // View once setting
        if userMessage.viewOnce {
            builder.viewOnce(true)
        }

        return builder
    }

    /// Whether the loaded list lacks the channel's last message, so a send must first reload
    /// the tail. Not "is it the bottom row": while the channel is open the user's own messages
    /// keep their send order, so the newest message on the server can sit above them.
    private var isMissingLastMessage: Bool {
        guard messageObserver.lastItem != nil,
              let lastMessage = channel.lastMessage
        else { return false }
        return messageObserver.indexPath { item in
            lastMessage.id != 0 ? item.id == lastMessage.id : item.tid == lastMessage.tid
        } == nil
    }

    open func createAndSendUserMessage(_ userMessage: UserSendMessage) {
        if isTyping {
            isTyping = false
        }
        scrollToRepliedMessageId = 0
        scrollToMessageIdIfSearching = 0
        pendingReplyJumpMessageId = 0
        bumpNavigationGeneration(reason: "send")
        if isMissingLastMessage {
            let offset = messageObserver.calculateMessageFetchOffset()
            messageObserver.restartObserver(fetchPredicate: messageObserver.defaultFetchPredicate, offset: offset)
        } else {
            messageObserver.update(predicate: messageObserver.defaultFetchPredicate)
        }

        if case let .edit(message) = userMessage.action,
           message.body == userMessage.text {
            if let oldBodyAttributes = message.bodyAttributes,
               let newBodyAttributes = userMessage.bodyAttributes {
                if oldBodyAttributes == newBodyAttributes {
                    return
                }
            } else {
                return
            }
        }
        let builder = makeBaseMessageBuilder(for: userMessage)
        var editAttachments = [Attachment]()
        switch userMessage.action {
        case let .edit(message):
            builder.id(message.id)
            builder.tid(Int(message.tid))
            userMessage.attachments?.removeAll()
            if let attachments = message.attachments?.filter({ $0.type != "link" }) {
                editAttachments += attachments.map { $0.builder.build() }
            }
            // A video's poster goes with it: its `pvw` names the preview.
            editAttachments += (message.previewAttachments ?? []).map { $0.builder.build() }
        default:
            break
        }

        if isThread {
            builder.parentMessageId(threadMessage!.id)
            builder.replyInThread(true)
        }

        if let metadata = userMessage.metadata {
            builder.metadata(metadata)
        }

        if let mentionUsers = userMessage.mentionUsers {
            builder.mentionUserIds(mentionUsers.map { $0.id })
        }

        var messages = [Message]()
        var linkAttachment = [Attachment]()
        if let attachment = userMessage.linkAttachments.first?.attachment {
            linkAttachment = [attachment]
        }

        if let bodyAttributes = userMessage.bodyAttributes {
            builder.bodyAttributes(bodyAttributes.map { .init(offset: $0.offset, length: $0.length, type: $0.type.rawValue, metadata: $0.metadata) })
        }

        if let items = userMessage.attachments, items.count > 0 {
            for (index, item) in items.enumerated() {
                if index == 0 {
                    builder.body(userMessage.text)
                } else {
                    builder.body("")
                }
                builder.attachments([item.attachment] + linkAttachment)
                messages.append(builder.build())
            }
        } else {
            builder.body(userMessage.text)
            builder.attachments(linkAttachment + editAttachments)
            messages.append(builder.build())
        }
        guard !messages.isEmpty else { return }

        let first = messages[0]
        sendUserMessagesInOrder(messages[...], action: userMessage.action)
        if let linkMetadata = userMessage.linkMetadata {
            let chatMessage = ChatMessage(message: first, channelId: channel.id)
            provider.storeLinkMetadata(linkMetadata, to: chatMessage)
        }
    }

    /// Sends `messages` (one per attachment of a single send) in the order the user picked them.
    ///
    /// Each message is handed to the sender only after the one before it was: stored, and its
    /// upload queued. Uploads run one at a time in queue order and a message goes out when its
    /// upload lands, so the hand-off order is the order the messages reach the server. They used
    /// to be started on timers a second apart, and the second one had no delay at all: it raced
    /// the first through `storePending`, and the receiver often saw 2, 1, 3, 4.
    private func sendUserMessagesInOrder(_ messages: ArraySlice<Message>, action: UserSendMessage.Action) {
        guard let next = messages.first else { return }
        // Strong `self`: the rest of the batch must still go out if the screen closes meanwhile.
        sendUserMessage(next, action: action) {
            DispatchQueue.main.async {
                self.sendUserMessagesInOrder(messages.dropFirst(), action: action)
            }
        }
    }

    /// Sends a poll message to the channel.
    /// - Parameter pollModel: The poll model containing question, options, and settings.
    open func sendPoll(_ pollModel: CreatePollModel) {
        if isTyping {
            isTyping = false
        }
        scrollToRepliedMessageId = 0
        scrollToMessageIdIfSearching = 0
        pendingReplyJumpMessageId = 0
        bumpNavigationGeneration(reason: "send")

        // Ensure observer is up to date
        if isMissingLastMessage {
            let offset = messageObserver.calculateMessageFetchOffset()
            messageObserver.restartObserver(fetchPredicate: messageObserver.defaultFetchPredicate, offset: offset)
        } else {
            messageObserver.update(predicate: messageObserver.defaultFetchPredicate)
        }

        let options = pollModel.options
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map {
                SceytChat.PollOption.Builder()
                    .id(UUID().uuidString)
                    .name($0)
                    .build()
            }

        let messageTid = chatClient.generateTId()

        let pollDetails = SceytChat.PollDetails.Builder()
            .pollId(String(messageTid))
            .name(pollModel.question)
            .description("")
            .options(options)
            .allowMultipleVotes(pollModel.allowMultipleAnswers)
            .anonymous(pollModel.isAnonymous)
            .allowVoteRetract(true)
            .build()

        // Create message builder with poll
        let builder = Message.Builder()
            .tid(messageTid)
            .type("poll")
            .body(pollModel.question)
            .poll(pollDetails)

        // Set reply context if applicable
        if let (replyMessage, action) = selectedMessageForAction, case .reply = action {
            builder.parentMessageId(replyMessage.id)
        }

        // Set thread context if applicable
        if isThread, let threadMessage {
            builder.parentMessageId(threadMessage.id)
            builder.replyInThread(true)
        }

        let message = builder.build()

        // Send the poll message
        sendUserMessage(message, action: .send)
    }
    
    open func sendUserMessage(
        _ message: Message,
        action: UserSendMessage.Action
    ) {
        sendUserMessage(message, action: action, didHandOff: nil)
    }

    /// - Parameter didHandOff: called once, when the message has been stored and handed to the
    ///   sender (its upload, if any, is queued), or when it is stored but can't be sent (the
    ///   channel could not be created on the server). Not the delivery: the ack comes later.
    open func sendUserMessage(
        _ message: Message,
        action: UserSendMessage.Action,
        didHandOff: (() -> Void)?
    ) {
        if case .edit = action {} else {
            // Announces the user's intent to send, not delivery. Observers use it to
            // react to "the user wrote something in this channel" (e.g. the channel
            // list ends an in-flight search once its result was actually used).
            NotificationCenter.default.post(
                name: .didSendUserMessage,
                object: nil,
                userInfo: [Self.didSendUserMessageChannelIdKey: channel.id]
            )
        }

        @Sendable func send(storeBeforeSend: Bool = false, completion: (@Sendable (Error?) -> Void)? = nil) {
            logger.verbose("[MESSAGE SEND] sendUserMessage messageSender")
            switch action {
            case .send, .reply, .forward:
                logger.verbose("[MESSAGE SEND] sendUserMessage messageSender send reply forward")
                messageSender.sendMessage(message, storeBeforeSend: storeBeforeSend) {[weak self] error in
                    logger.verbose("[MESSAGE SEND] sendUserMessage messageSender send reply forward completion")
                    guard let self else { return }
                    if case .reload = isRestartingMessageObserver {
                        isRestartingMessageObserver = .none
                    }
                    completion?(error)
                }
            case .edit:
                logger.verbose("[MESSAGE SEND] sendUserMessage messageSender edit")
                messageSender.editMessage(message, storeBeforeSend: storeBeforeSend) {[weak self] error in
                    logger.verbose("[MESSAGE SEND] sendUserMessage messageSender edit completion")
                    guard let self else { return }
                    if case .reload = isRestartingMessageObserver {
                        isRestartingMessageObserver = .none
                    }
                    completion?(error)
                }
            }
        }
        
        // Fired from more than one path below; a second hand-off would start the next message
        // of the batch twice (see `OneShotCallback`).
        let handOff = OneShotCallback<Void> { _ in didHandOff?() }

        if channel.unSynched {
            logger.verbose("[MESSAGE SEND] sendUserMessage channel unSynched")
            Task { // may need priority
                logger.verbose("[MESSAGE SEND] sendUserMessage channel unSynched task started")
                do {
                    if let channel = try await self.channelCreator.createChannelOnServerIfNeeded(channelId: self.channel.id) {
                        self.updateLocalChannel(channel) {
                            logger.verbose("[MESSAGE SEND] sendUserMessage local channel updated")
                            send(storeBeforeSend: true) { [weak self] error in
                                guard let self, error == nil else { return }   // only on successful ack
                                DispatchQueue.main.async {
                                    logger.verbose("[MESSAGE SEND] sendUserMessage ack — loading previous messages")
                                    // Mirror reconcileDirectChannelAfterSyncIfNeeded: pull the preceding
                                    // history from the server now that the channel is real and acked.
                                    if self.chatClient.connectionState == .connected {
                                        self.loadLastMessages()
                                    } else {
                                        self.loadLastMessagesAfterConnect = true
                                    }
                                }
                            }
                            // The store of this message has started (on a context of its own); the
                            // next message of the batch can start now.
                            handOff.fire(())
                        }
                    } else {
                        logger.verbose("[MESSAGE SEND] sendUserMessage channel exists")
                        send()
                        handOff.fire(())
                    }
                } catch {
                    logger.verbose("[MESSAGE SEND] sendUserMessage channel unSynched error \(error)")
                    provider.storePending(message: message) { _ in
                        handOff.fire(())
                    }
                }
            }
        } else {
            logger.verbose("[MESSAGE SEND] sendUserMessage channel synched")
            provider.storePending(message: message) { _ in
                logger.verbose("[MESSAGE SEND] sendUserMessage channel synched send")
                send()
                handOff.fire(())
            }
        }
    }
    
    open func share(
        message: ChatMessage,
        to channelIds: [ChannelId],
        forward: Bool,
        completion: (() -> Void)? = nil
    ) {
        guard !channelIds.isEmpty else {
            completion?()
            return
        }
        let builder = message.builder
        builder.id(0)
        builder.tid(0)
        builder.parentMessageId(0)
        if forward {
            builder.forwardingMessageId(message.id)
            // Source link attachments may have empty url/metadata when the source
            // message is itself a forward — the server doesn't repopulate link details
            // on forwards. Re-derive them from the body so the recipient gets a real,
            // openable URL, mirroring the original-send path in `UserSendMessage`.
            let sourceLinks = (message.attachments ?? []).filter { $0.type == "link" }
            // Carry forward the user's "hide link preview" choice from the original.
            // Stored inside each link attachment's metadata JSON as `hld`; keyed here
            // by the attachment's url so we can match it to the freshly detected one.
            let hideByURL: [String: Bool] = sourceLinks.reduce(into: [:]) { acc, a in
                guard let urlStr = a.url, !urlStr.isEmpty,
                      let hide = a.imageDecodedMetadata?.hideLinkDetails
                else { return }
                acc[urlStr] = hide
            }
            // A video's poster goes with it: its `pvw` names the preview.
            let nonLinks = ((message.attachments ?? []).filter { $0.type != "link" } + (message.previewAttachments ?? []))
                .map { $0.builder.build() }
            let freshLinks = DataDetector.getLinks(text: message.body).map { url -> Attachment in
                let cached = LinkMetadataProvider.default.metadata(for: url.normalizedURL)
                let hide = hideByURL[url.absoluteString] ?? false
                return AttachmentModel(link: url, linkMetaData: cached, hideLinkDetails: hide)
                    .attachmentBuilder.build()
            }
            builder.attachments(nonLinks + freshLinks)
        }
        let group = DispatchGroup()
        for channelId in channelIds {
            group.enter()
            let forwardedMessage = builder.build()
            Components.channelMessageSender
                .init(channelId: channelId)
                .sendMessage(forwardedMessage) { _ in
                    group.leave()
                }
        }
        group.notify(queue: .main) {
            completion?()
        }
    }
    
    open func share(
        messages: [ChatMessage],
        to channelIds: [ChannelId],
        completion: (() -> Void)? = nil
    ) {
        guard !channelIds.isEmpty else {
            completion?()
            return
        }
        let group = DispatchGroup()
        messages.forEach {
            group.enter()
            share(message: $0, to: channelIds, forward: $0.incoming) {
                group.leave()
            }
        }
        group.notify(queue: .main) {
            completion?()
        }
    }
    
    open func deleteMessage(
        layoutModel: MessageLayoutModel,
        type: DeleteMessageType
    ) {
        layoutModel.message.attachments?.forEach {
            AttachmentTransfer.default.taskFor(message: layoutModel.message, attachment: $0)?.cancel()
        }
        if layoutModel.message.id == 0 {
            // Pending or failed: the message has no server id, so it is deleted by tid. The
            // server may already hold it (ack lost, or the send lands later), so the intent is
            // stored and retried until confirmed.
            messageSender.deleteMessage(pendingMessage: layoutModel.message, type: type)
        } else {
            messageSender.deleteMessage(id: layoutModel.message.id, type: type)
        }
    }
    
    // MARK: Pinned messages

    /// The channel's live pins, in pin order (oldest pin first).
    public private(set) var pinnedMessages: [PinnedMessage] = []

    /// Feeds the pinned banner and the pinned list.
    ///
    /// A plain `DatabaseObserver`, not a lazy one: the set is small and fully materialized.
    /// It needs no `relationshipKeyPathsForRefreshing` — `PinnedMessageDTO` holds no
    /// relationships, and its preview snapshot is refreshed from the write side by
    /// `NSManagedObjectContext.syncPin(for:)`. See `PinnedMessageDTO`.
    public private(set) lazy var pinnedMessageObserver: DatabaseObserver<PinnedMessageDTO, PinnedMessage> =
        ChannelViewModel.makePinnedMessageObserver(channelId: channel.id, database: SceytChatUIKit.shared.database)

    /// On `viewContext`, not `backgroundReadOnlyObservableContext`: `startPinnedMessageObserver()`
    /// runs on main while the chat opens, and `DatabaseObserver.startObserver()` fetches
    /// synchronously. On the shared observable context that blocked main behind the message
    /// observer, whose layout work (`TextSizeMeasure`) can itself wait on main — a deadlock and
    /// 0x8BADF00D watchdog kill (WAAFI 8.3.24). On `viewContext` the fetch runs on main without
    /// waiting on another queue, the initial load stays synchronous, and `onDidChange` arrives
    /// on main. The set is a handful of rows, as `ChannelPinnedMessageListViewModel` (also on
    /// `viewContext`) already relies on. See `PinnedMessageObserverDeadlockTests`.
    static func makePinnedMessageObserver(
        channelId: ChannelId,
        database: Database
    ) -> DatabaseObserver<PinnedMessageDTO, PinnedMessage> {
        DatabaseObserver<PinnedMessageDTO, PinnedMessage>(
            request: PinnedMessageDTO.fetchRequest(channelId: channelId),
            context: database.viewContext
        ) { $0.convert() }
    }

    private var didStartPinnedMessageObserver = false

    open func startPinnedMessageObserver() {
        // Pinning off: no observer, so `pinnedMessages` stays empty and the banner has nothing
        // to show even for pins an earlier run of the app left on disk.
        guard SceytChatUIKit.shared.config.isMessagePinningEnabled else { return }
        // The observer lives on `viewContext`; its synchronous fetch must run on main.
        assert(Thread.isMainThread, "startPinnedMessageObserver() must be called on the main thread")
        didStartPinnedMessageObserver = true
        pinnedMessageObserver.onDidChange = { [weak self] _ in
            self?.reloadPinnedMessages()
        }
        try? pinnedMessageObserver.startObserver()
        reloadPinnedMessages()
    }

    open func reloadPinnedMessages() {
        // `items` is dictionary-backed and unordered; the banner's paging depends on the
        // request's pin-id sort, so read the ordered view.
        let items = pinnedMessageObserver.orderedItems.filter { !$0.isExpired }
        pinnedMessages = items
        event = .updatePinnedMessages(items)
    }

    /// Reconciles this channel's pins against the server, the way `syncChannels` reconciles the
    /// channel list.
    ///
    /// Nothing here feeds the UI directly: the observer above has already started, so the banner
    /// is showing whatever was on disk the moment the screen opened, and this sweep only writes
    /// to the database. Pages land progressively and the reconcile drops what the server no
    /// longer reports; the observer repaints either way.
    ///
    /// `open` so a host that manages pin state itself can suppress it.
    open func syncPinnedMessages() {
        // `SyncService.syncChannelPins` refuses too — this is the early exit for the two call
        // sites here (channel open, and every reconnection) so a disabled feature logs nothing.
        guard SceytChatUIKit.shared.config.isMessagePinningEnabled else { return }
        SyncService.syncChannelPins(channelId: channel.id)
    }

    /// Pins a message for this channel.
    ///
    /// - Parameter pinnedUntil: when the pin lapses; `nil` is open-ended.
    ///
    /// Stores the pin as an intent, then sends it — `ChannelPinnedMessageProvider` owns both
    /// halves, which is why this call site did not have to move when pinning stopped being
    /// local-only.
    ///
    /// An error here is not a failure to pin: the intent is on disk and the next sync sends it.
    /// The "X pinned" system message is **not** posted from here — it is posted from the server's
    /// ack, which for a pin taken offline is minutes later. See
    /// `ChannelPinnedMessageProvider.confirm`.
    open func pinMessage(
        layoutModel: MessageLayoutModel,
        scope: PinnedMessage.Scope,
        pinnedUntil: Date? = nil
    ) {
        guard SceytChatUIKit.shared.config.isMessagePinningEnabled else {
            logger.warn("Pin message ignored: config.isMessagePinningEnabled is false")
            return
        }
        pinnedMessageProvider.pin(
            message: layoutModel.message,
            scope: scope,
            pinnedUntil: pinnedUntil
        ) { error in
            logger.errorIfNotNil(error, "Pin message")
        }
    }

    open func unpinMessage(layoutModel: MessageLayoutModel) {
        guard SceytChatUIKit.shared.config.isMessagePinningEnabled else {
            logger.warn("Unpin message ignored: config.isMessagePinningEnabled is false")
            return
        }
        pinnedMessageProvider.unpin(message: layoutModel.message) { error in
            logger.errorIfNotNil(error, "Unpin message")
        }
    }

    /// A message can be pinned when it exists on this channel, is not ephemeral, and has
    /// reached the server.
    ///
    /// The ephemeral half mirrors the guard in `NSManagedObjectContext.pinMessage`, so the
    /// menu never offers an action the store will refuse. The delivery-status half is a UI
    /// rule: a pending or failed message has no server id yet, so a pin taken on it would
    /// be invisible to the other members and would not survive the resend (which allocates
    /// a new message id). `model.messageDeliveryStatus` is checked alongside
    /// `message.deliveryStatus` because attachment uploads move the cell's status ahead of
    /// the stored one — the same pairing `canShare(model:)` uses.
    ///
    /// Override to apply your own rule — e.g. to restrict pinning to channel admins:
    ///
    /// ```swift
    /// override func canPin(model: MessageLayoutModel) -> Bool {
    ///     super.canPin(model: model) && model.channel.userRole == "admin"
    /// }
    /// ```
    open func canPin(model: MessageLayoutModel) -> Bool {
        guard SceytChatUIKit.shared.config.isMessagePinningEnabled else { return false }
        let message = model.message
        guard message.state != .deleted,
              !message.transient,
              !message.viewOnce,
              !Self.unpinnableDeliveryStatuses.contains(message.deliveryStatus),
              !Self.unpinnableDeliveryStatuses.contains(model.messageDeliveryStatus)
        else { return false }
        return true
    }

    /// Delivery statuses that block pinning: the message is not on the server, so a pin on
    /// it has nothing to point at for the other members.
    open class var unpinnableDeliveryStatuses: Set<ChatMessage.DeliveryStatus> {
        [.pending, .failed]
    }

    /// An existing pin can always be lifted, whatever `canPin(model:)` says about taking a
    /// new one — otherwise a pin could be stranded on a message that later stops meeting the
    /// pinning conditions.
    open func canUnpin(model: MessageLayoutModel) -> Bool {
        guard SceytChatUIKit.shared.config.isMessagePinningEnabled else { return false }
        return model.message.isPinned && model.message.state != .deleted
    }

    open func deleteSelectedMessages(type: DeleteMessageType) {
        selectedMessages.forEach {
            deleteMessage(layoutModel: $0, type: type)
        }
    }
    
    open func deleteAllMessages(
            forMeOnly: Bool,
            completion: @escaping (Error?) -> Void
        ) {
            channelProvider.deleteAllMessages(
                forEveryone: !forMeOnly
            ) { [weak self] error in
                if error == nil {
                    DispatchQueue.main.async {
                        self?.isInitialLoad = true
                        self?.messageObserver.restartObserver(
                            fetchPredicate: self?.messageObserver.fetchPredicate ?? NSPredicate(value: true)
                        ) {}
                    }
                }
                completion(error)
            }
        }
    
    open func addReaction(
        layoutModel: MessageLayoutModel,
        key: String, score: UInt16 = 1
    ) {
        if selectedEmojis(identifier: .init(value: layoutModel)).contains(key) {
            return
        }
        provider.addReactionToMessage(id: layoutModel.message.id, key: key, score: score)
    }
    
    open func canDeleteReaction(
        message: ChatMessage,
        key: String
    ) -> Bool {
        return message.userReactions?.contains(where: { $0.key == key }) == true
    }
    
    open func deleteReaction(
        layoutModel: MessageLayoutModel,
        key: String
    ) {
        provider.deleteReactionFromMessage(
            message: layoutModel.message,
            key: key
        )
    }
    
    // MARK: - Poll Operations
    
    open func hasPendingPollVote(for messageId: MessageId) -> Bool {
        return pendingPollVotes[messageId] == true
    }
    
    open func addPollVote(
        layoutModel: MessageLayoutModel,
        pollViewModel: PollViewModel,
        optionId: String
    ) {
        guard let poll = layoutModel.message.poll else { return }

        // Check if there's already a pending vote for this message
        if pendingPollVotes[layoutModel.message.id] == true {
            return
        }

        // Mark vote as pending
        pendingPollVotes[layoutModel.message.id] = true

        // Post optimistic UI update notification
        postOptimisticPollUpdate(
            messageId: layoutModel.message.id,
            layoutModel: layoutModel,
            currentPollViewModel: pollViewModel,
            addOptionId: optionId,
            removeOptionId: nil
        )

        provider.addPollVote(
            messageId: layoutModel.message.id,
            pollId: poll.id,
            optionId: optionId
        ) { [weak self] error in
            // Clear pending state when request completes
            self?.pendingPollVotes[layoutModel.message.id] = false
        }

        releasePendingPollVoteGuardIfUITesting(messageId: layoutModel.message.id)
    }

    /// UI-test hook: the deterministic test session never connects, so the vote
    /// request above never completes and the guard would swallow every later tap.
    /// See `SceytChatUIKit.uiTestPollVotesCompleteLocally`.
    private func releasePendingPollVoteGuardIfUITesting(messageId: MessageId) {
        #if DEBUG
        guard SceytChatUIKit.uiTestPollVotesCompleteLocally else { return }
        pendingPollVotes[messageId] = false
        #endif
    }

    open func deletePollVote(
        layoutModel: MessageLayoutModel,
        pollViewModel: PollViewModel,
        optionId: String
    ) {
        guard let poll = layoutModel.message.poll else { return }

        // Check if there's already a pending vote for this message
        if pendingPollVotes[layoutModel.message.id] == true {
            return
        }

        // Mark vote as pending
        pendingPollVotes[layoutModel.message.id] = true

        // Post optimistic UI update notification
        postOptimisticPollUpdate(
            messageId: layoutModel.message.id,
            layoutModel: layoutModel,
            currentPollViewModel: pollViewModel,
            addOptionId: nil,
            removeOptionId: optionId
        )

        provider.deletePollVote(
            messageId: layoutModel.message.id,
            pollId: poll.id,
            optionId: optionId
        ) { [weak self] error in
            // Clear pending state when request completes
            self?.pendingPollVotes[layoutModel.message.id] = false
        }

        releasePendingPollVoteGuardIfUITesting(messageId: layoutModel.message.id)
    }

    open func retractPollVote(
        layoutModel: MessageLayoutModel,
        pollViewModel: PollViewModel,
        completion: ((Error?) -> Void)? = nil
    ) {
        guard let poll = layoutModel.message.poll else {
            completion?(nil)
            return
        }
        
        // Check if there's already a pending vote for this message
        if pendingPollVotes[layoutModel.message.id] == true {
            completion?(nil)
            return
        }
        
        // Mark vote as pending
        pendingPollVotes[layoutModel.message.id] = true
        
        // Optimistically update all selected options: deselect, decrease vote count, and remove current user from voters
        var updatedOptions = pollViewModel.options.map { option -> PollOptionViewModel in
            if option.isSelected {
                var updatedOption = option
                updatedOption.isSelected = false
                updatedOption.voteCount = max(0, option.voteCount - 1)
                // Remove current user from voters
                updatedOption.voters = option.voters.filter { $0.id != SceytChatUIKit.shared.currentUserId }
                return updatedOption
            }
            return option
        }
        
        // Recalculate progress based on new vote counts
        let maxVotes = updatedOptions.map { $0.voteCount }.max() ?? 1
        updatedOptions = updatedOptions.map { option in
            var updatedOption = option
            updatedOption.progress = maxVotes > 0 ? Float(option.voteCount) / Float(maxVotes) : 0.0
            return updatedOption
        }
        
        // Create updated poll view model
        let updatedPollViewModel = PollViewModel(
            pollId: pollViewModel.pollId,
            question: pollViewModel.question,
            pollTypeText: pollViewModel.pollTypeText,
            options: updatedOptions,
            totalVotes: pollViewModel.totalVotes,
            closed: pollViewModel.closed,
            anonymous: pollViewModel.anonymous,
            allowMultipleVotes: pollViewModel.allowMultipleVotes,
            allowVoteRetract: pollViewModel.allowVoteRetract
        )
        
        // Post optimistic UI update notification
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .didUpdateMessagePoll,
                object: nil,
                userInfo: ["pollUIModel": updatedPollViewModel]
            )
        }
        
        provider.retractPollVote(
            messageId: layoutModel.message.id,
            pollId: poll.id
        ) { [weak self] error in
            // Clear pending state when request completes
            self?.pendingPollVotes[layoutModel.message.id] = false
            completion?(error)
        }
    }
    
    open func closePoll(
        layoutModel: MessageLayoutModel,
        pollViewModel: PollViewModel,
        completion: ((Error?) -> Void)? = nil
    ) {
        guard let poll = layoutModel.message.poll else {
            completion?(nil)
            return
        }
        
        provider.closePoll(
            messageId: layoutModel.message.id,
            pollId: poll.id,
            completion: completion
        )
    }
    
    // MARK: - Poll Update Helpers
    
    private func postOptimisticPollUpdate(
        messageId: MessageId,
        layoutModel: MessageLayoutModel,
        currentPollViewModel: PollViewModel,
        addOptionId: String?,
        removeOptionId: String?
    ) {
        if let pollUIModel = createOptimisticPollViewModel(
            messageId: messageId,
            layoutModel: layoutModel,
            currentPollViewModel: currentPollViewModel,
            addOptionId: addOptionId,
            removeOptionId: removeOptionId,
            isClosed: nil
        ) {
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .didUpdateMessagePoll,
                    object: nil,
                    userInfo: ["pollUIModel": pollUIModel]
                )
            }
        }
    }

    private func createOptimisticPollViewModel(
        messageId: MessageId,
        layoutModel: MessageLayoutModel,
        currentPollViewModel: PollViewModel,
        addOptionId: String?,
        removeOptionId: String?,
        isClosed: Bool?
    ) -> PollViewModel? {
        guard let currentUserId = SceytChatUIKit.shared.currentUserId, let poll = layoutModel.message.poll else {
            return nil
        }

        let currentUser = ChatUser(user: SceytChatUIKit.shared.chatClient.user)
        let isSingleSelection = !poll.allowMultipleVotes
        var updatedOptions = currentPollViewModel.options

        // Helper function to get voters from poll for a specific option
        func getVotersFromPoll(for optionId: String) -> [ChatUser] {
            poll.votes
                .filter { $0.optionId == optionId }
                .compactMap(\.user)
        }

        // Handle selection state updates
        if isSingleSelection {
            // For single selection: when adding an option, deselect all others
            if let addOptionId {
                // Create new options array with updated selection state and vote counts
                updatedOptions = updatedOptions.map { option -> PollOptionViewModel in
                    // Get voters from poll for this option
                    var updatedVoters = getVotersFromPoll(for: option.id)
                    
                    // Find the previously selected option (if different from the new one)
                    let wasPreviouslySelected = option.isSelected && option.id != addOptionId
                    
                    if wasPreviouslySelected {
                        // Remove current user from previously selected option's voters
                        updatedVoters = updatedVoters.filter { $0.id != currentUserId }
                    }
                    
                    // Update selection state: only the new option should be selected
                    let isSelected = option.id == addOptionId
                    
                    // Increase vote count and add current user for the newly selected option
                    var voteCount = option.voteCount
                    if option.id == addOptionId {
                        voteCount = option.voteCount + 1
                        // Append current user if not already in voters array
                        if !updatedVoters.contains(where: { $0.id == currentUserId }) {
                            updatedVoters.append(currentUser)
                        }
                    } else if wasPreviouslySelected {
                        voteCount = max(0, option.voteCount - 1)
                    } else if option.isSelected {
                        // For other options that remain selected, ensure current user is in voters
                        if !updatedVoters.contains(where: { $0.id == currentUserId }) {
                            updatedVoters.append(currentUser)
                        }
                    }
                    
                    return PollOptionViewModel(
                        id: option.id,
                        text: option.text,
                        voteCount: voteCount,
                        progress: option.progress,
                        selected: isSelected,
                        isAnonymous: option.isAnonymous,
                        isIncoming: option.isIncoming,
                        isClosed: option.isClosed,
                        voters: updatedVoters
                    )
                }
            } else if let removeOptionId {
                // Removing a vote in single selection means deselecting it
                updatedOptions = updatedOptions.map { option -> PollOptionViewModel in
                    if option.id == removeOptionId {
                        // Get voters from poll and remove current user
                        let updatedVoters = getVotersFromPoll(for: option.id)
                            .filter { $0.id != currentUserId }
                        return PollOptionViewModel(
                            id: option.id,
                            text: option.text,
                            voteCount: max(0, option.voteCount - 1),
                            progress: option.progress,
                            selected: false,
                            isAnonymous: option.isAnonymous,
                            isIncoming: option.isIncoming,
                            isClosed: option.isClosed,
                            voters: updatedVoters
                        )
                    }
                    // For other options, get voters from poll
                    var voters = getVotersFromPoll(for: option.id)
                    // Ensure current user is in voters if option is selected
                    if option.isSelected && !voters.contains(where: { $0.id == currentUserId }) {
                        voters.append(currentUser)
                    }
                    return PollOptionViewModel(
                        id: option.id,
                        text: option.text,
                        voteCount: option.voteCount,
                        progress: option.progress,
                        selected: option.isSelected,
                        isAnonymous: option.isAnonymous,
                        isIncoming: option.isIncoming,
                        isClosed: option.isClosed,
                        voters: voters
                    )
                }
            }
        } else {
            if let addOptionId {
                updatedOptions = updatedOptions.map { option -> PollOptionViewModel in
                    if option.id == addOptionId {
                        // Get voters from poll and add current user
                        var updatedVoters = getVotersFromPoll(for: option.id)
                        // Append current user if not already in voters array
                        if !updatedVoters.contains(where: { $0.id == currentUserId }) {
                            updatedVoters.append(currentUser)
                        }
                        return PollOptionViewModel(
                            id: option.id,
                            text: option.text,
                            voteCount: option.voteCount + 1,
                            progress: option.progress,
                            selected: true,
                            isAnonymous: option.isAnonymous,
                            isIncoming: option.isIncoming,
                            isClosed: option.isClosed,
                            voters: updatedVoters
                        )
                    }
                    // For other options, get voters from poll
                    var voters = getVotersFromPoll(for: option.id)
                    // Ensure current user is in voters if option is selected
                    if option.isSelected && !voters.contains(where: { $0.id == currentUserId }) {
                        voters.append(currentUser)
                    }
                    return PollOptionViewModel(
                        id: option.id,
                        text: option.text,
                        voteCount: option.voteCount,
                        progress: option.progress,
                        selected: option.isSelected,
                        isAnonymous: option.isAnonymous,
                        isIncoming: option.isIncoming,
                        isClosed: option.isClosed,
                        voters: voters
                    )
                }
            } else if let removeOptionId {
                updatedOptions = updatedOptions.map { option -> PollOptionViewModel in
                    if option.id == removeOptionId {
                        // Get voters from poll and remove current user
                        let updatedVoters = getVotersFromPoll(for: option.id)
                            .filter { $0.id != currentUserId }
                        return PollOptionViewModel(
                            id: option.id,
                            text: option.text,
                            voteCount: max(0, option.voteCount - 1),
                            progress: option.progress,
                            selected: false,
                            isAnonymous: option.isAnonymous,
                            isIncoming: option.isIncoming,
                            isClosed: option.isClosed,
                            voters: updatedVoters
                        )
                    }
                    // For other options, get voters from poll
                    var voters = getVotersFromPoll(for: option.id)
                    // Ensure current user is in voters if option is selected
                    if option.isSelected && !voters.contains(where: { $0.id == currentUserId }) {
                        voters.append(currentUser)
                    }
                    return PollOptionViewModel(
                        id: option.id,
                        text: option.text,
                        voteCount: option.voteCount,
                        progress: option.progress,
                        selected: option.isSelected,
                        isAnonymous: option.isAnonymous,
                        isIncoming: option.isIncoming,
                        isClosed: option.isClosed,
                        voters: voters
                    )
                }
            }
        }

        // Recalculate progress based on new vote counts
        let maxVotes = updatedOptions.map { $0.voteCount }.max() ?? 1
        updatedOptions = updatedOptions.map { option in
            var updatedOption = option
            updatedOption.progress = maxVotes > 0 ? Float(option.voteCount) / Float(maxVotes) : 0.0
            return updatedOption
        }

        // Update closed state if provided
        if let isClosed {
            updatedOptions = updatedOptions.map { option in
                var updatedOption = option
                updatedOption.isClosed = isClosed
                return updatedOption
            }
        }

        // Recalculate total votes based on updated vote counts
        let totalVotes = updatedOptions.reduce(0) { $0 + $1.voteCount }

        // Create new PollViewModel with updated options
        return PollViewModel(
            pollId: currentPollViewModel.pollId,
            question: currentPollViewModel.question,
            pollTypeText: currentPollViewModel.pollTypeText,
            options: updatedOptions,
            totalVotes: totalVotes,
            closed: currentPollViewModel.closed,
            anonymous: currentPollViewModel.anonymous,
            allowMultipleVotes: currentPollViewModel.allowMultipleVotes,
            allowVoteRetract: currentPollViewModel.allowVoteRetract
        )
    }

    open func report(layoutModel: MessageLayoutModel) {
        // TODO: Report Message
        logger.debug("Report Message")
    }
    
    open func updateDraftMessage(_ message: NSAttributedString?) {
        let isEmpty = message?.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        let text = isEmpty ? nil : message
        let date = text == nil ? nil : Date()
        channelProvider.saveDraftMessage(text, at: date)
    }

    /// Persists the whole input-bar state. `body` is always the next *new* message, so in edit
    /// mode the caller passes the parked pre-edit draft here and the text being edited as
    /// `editBody` — that keeps a pending edit out of the channel list's "Draft:" preview.
    open func updateDraft(
        body: NSAttributedString?,
        editBody: NSAttributedString? = nil,
        attachments: [AttachmentModel] = [],
        voiceRecording: AttachmentModel? = nil,
        viewOnce: Bool = false,
        target: DraftMessage.Target? = nil
    ) {
        let draft = DraftMessage(
            channelId: channel.id,
            body: body,
            editBody: editBody,
            createdAt: Date(),
            target: target,
            attachments: attachments,
            voiceRecording: voiceRecording,
            viewOnce: viewOnce
        )
        channelProvider.saveDraft(draft, at: draft.hasContent ? Date() : nil)
    }

    /// Clears every trace of the draft — used after a successful send, where the action must be
    /// dropped explicitly because `selectedMessageForAction` is still set at that point.
    open func clearDraft() {
        channelProvider.saveDraft(DraftMessage(channelId: channel.id), at: nil)
    }

    open func loadDraft(completion: @escaping (DraftMessage?) -> Void) {
        channelProvider.fetchDraft(completion: completion)
    }

    /// The draft, read inline. See `ChannelProvider.fetchDraft()`.
    open func loadDraft() -> DraftMessage? {
        channelProvider.fetchDraft()
    }

    /// The reply/edit target as the input bar's own state, ready to persist.
    open var draftTarget: DraftMessage.Target? {
        guard let (message, action) = selectedMessageForAction else { return nil }
        switch action {
        case .reply: return .init(message: message, isReply: true)
        case .edit: return .init(message: message, isReply: false)
        case .forward: return nil
        }
    }
    
    open func stopFileTransfer(message: ChatMessage, attachment: ChatMessage.Attachment, reason: String = "chat: message cell button") {
        self.attachmentTransfer.stopTransfer(message: message, attachment: attachment, reason: reason)
    }
    
    open func resumeFileTransfer(message: ChatMessage, attachment: ChatMessage.Attachment) {
        self.attachmentTransfer.resumeTransfer(message: message, attachment: attachment, reason: "chat: message cell button") {[weak self] status in
            if let self, !status {
                if message.deliveryStatus == .pending, attachment.filePath != nil {
                    attachment.status = .pending
                    self.messageSender.resendMessage(message)
                } else if attachment.url != nil {
                    attachment.status = .pending
                    self.attachmentTransfer.downloadMessageAttachmentsIfNeeded(
                        message: message,
                        attachments: [attachment]
                    ) { [weak self] resolvedMessage, error in
                        guard let self, let error else {
                            return
                        }
                        let source = resolvedMessage ?? message
                        let failed = (source.attachments ?? []).filter { $0.status == .failedDownloading }
                        for atch in failed {
                            self.didFailDownloadingAttachment(
                                message: source,
                                attachment: atch,
                                error: error
                            )
                        }
                    }
                }
            }
        }
    }

    open func didFailDownloadingAttachment(
        message: ChatMessage,
        attachment: ChatMessage.Attachment,
        error: Error
    ) {}

    open func downloadMessageAttachmentsIfNeeded(layoutModel: MessageLayoutModel) {
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            var attachmentsToDownload: [ChatMessage.Attachment]? = nil
            if !layoutModel.contentOptions.contains(.link) {
                attachmentsToDownload = layoutModel.message.attachments?.filter { $0.type != "link" }
            }

            self.attachmentTransfer
                .downloadMessageAttachmentsIfNeeded(
                    message: layoutModel.message,
                    attachments: attachmentsToDownload
                ) { [weak self] resolvedMessage, error in
                    guard let self, let error else { return }
                    let source = resolvedMessage ?? layoutModel.message
                    let failed = (source.attachments ?? [])
                        .filter { $0.status == .failedDownloading }
                    for attachment in failed {
                        self.didFailDownloadingAttachment(
                            message: source,
                            attachment: attachment,
                            error: error
                        )
                    }
                }
        }
    }
    
    //MARK: Emojis
    open func selectedEmojis(identifier: Identifier) -> [String] {
        if let model = identifier.value as? MessageLayoutModel {
            return ((model.message.userReactions?
                .sorted(by: { $0.id > $1.id })
                .map { $0.key }
                     ?? []) +
                    (model.message.userPendingReactions?
                        .sorted(by: { $0.createdAt > $1.createdAt })
                        .map { $0.key }
                     ?? [])).unique
        }
        return []
    }
    
    open func isReactionLimitReached(identifier: Identifier) -> Bool {
        guard SceytChatUIKit.shared.config.messageReactionPerUserLimit > 0
        else { return true }
        if let model = identifier.value as? MessageLayoutModel {
            return (model.message.userReactions?.count ?? 0) + (model.message.userPendingReactions?.count ?? 0) >= SceytChatUIKit.shared.config.messageReactionPerUserLimit
        }
        return false
    }
    
    open func emojis(identifier: Identifier) -> [String] {
        let emojiMaxCount = Int(SceytChatUIKit.shared.config.messageReactionPerUserLimit)
        var defaultReactions = SceytChatUIKit.shared.config.defaultReactions
        let selectedReactions = selectedEmojis(identifier: identifier)
        guard !selectedReactions.isEmpty else {
            return defaultReactions
        }
        var emojis = [String]()
        emojis.reserveCapacity(emojiMaxCount)
        emojis.append(contentsOf: selectedReactions.prefix(emojiMaxCount))
        guard emojis.count < emojiMaxCount
        else {
            return emojis
        }
        if !selectedReactions.isEmpty {
            defaultReactions.removeAll(where: {
                selectedReactions.contains($0)
            })
            emojis.append(contentsOf: defaultReactions.prefix(emojiMaxCount - selectedReactions.count))
            return emojis
        }
        return defaultReactions
        
    }
    
    open func showPlusAfterEmojis(identifier: Identifier) -> Bool {
        let selectedReactions = selectedEmojis(identifier: identifier)
        return selectedReactions.count < SceytChatUIKit.shared.config.messageReactionPerUserLimit
    }
    
    //MARK: Join channel
    open func join(_ completion: ((Error?) -> Void)?) {
        channelProvider
            .join(completion: completion)
        
    }
    
    open func refreshChannel() {
        channelObserver.refresh(at: .zero)
    }
    
    //MARK: Presence
    open func subscribeToPeerPresence() {
        if channel.isDirect, let peer = channel.peer {
            if let presence = presenceProvider.presence(userId: peer.id)?.presence {
                peerPresence = presence
            }
            // Pinned: the header's last seen is the point of this screen, so the peer must stay
            // polled however many rows (the list behind this chat, member lists) subscribe later.
            presenceProvider.subscribe(userId: peer.id, owner: self, priority: .pinned) { [weak self] presence in
                DispatchQueue.main.async { [weak self] in
                    guard let self
                    else { return }
                    if let peer = self.channel.peer, peer.id == presence.userId {
                        let chatUser = ChatUser(user: presence.user)
                        if chatUser !~= peer,
                           let channel = self.channelObserver.item(at: .zero),
                           channel.id == self.channel.id {
                            self.channelObserver.refresh(at: .zero)
                        }
                    }
                    self.event = .changePresence(userPresence: presence)
                    self.peerPresence = presence.presence
                }
            }
        }
    }
    
    open func unsubscribeToPeerPresence() {
        presenceProvider.unsubscribe(owner: self)
    }
    
    // MARK: Search
    open func startMessagesSearch() {
        if !isSearching {
            searchResult?.resetCache()
            isSearching = true
        }
    }
    
    open func stopMessagesSearch() {
        if isSearching {
            isSearching = false
            searchResult?.resetCache()
        }
        messageObserver.resetRangePredicateIfNeeded(restartObserver: false)
    }
    
    open func searchMessages(with query: String) {
        guard !query.isEmpty else {
            searchResult?.resetCache()
            return
        }
        isSearchResultsLoading = true
        
        searchResult = .init(
            channelId: channel.id,
            searchFields: [
                .init(
                    key: .body,
                    search: .contains,
                    searchWord: query
                )
            ])
        
        searchResult.loadNextMessages({[weak self] messages, error in
            self?.searchResult.resetCache()
            guard let self, let messages, !messages.isEmpty
            else {
                self?.isSearchResultsLoading = false
                return
            }
            updateSearchedMessageFromDatabase(messages: messages) { [weak self] chatMessages in
                guard let self, !chatMessages.isEmpty
                else {
                    self?.isSearchResultsLoading = false
                    return
                }
                self.searchResult.addCache(items: chatMessages.map { $0.id }.reversed())
                if let lastFound = chatMessages.last?.id {
                    self.scrollToMessageIdIfSearching = lastFound
                    searchDirection = .next
                    self.loadNearMessagesOfSearchMessage(id: lastFound)
                }
            }
        })
    }
    
    open func findPreviousSearchedMessage() {
        guard let messageId = searchResult.prevItem()
        else {
            logger.verbose("find prev searched message - message id not find")
            return
        }
        if let indexPath = indexPathOf(messageId: messageId) {
            searchResult.prev()
            scroll(to: indexPath, messageId: messageId)
        } else {
            scrollToMessageIdIfSearching = messageId
            searchDirection = .prev
            isSearchResultsLoading = true
            bumpNavigationGeneration(reason: "search prev → \(messageId)")
            messageObserver.restartToNear(at: messageId) {[weak self] isDone in
                guard let self else { return }
                self.isSearchResultsLoading = false
                self.searchResult.prev()
                if isDone {
                    self.isRestartingMessageObserver = .reloadAndSelect
                } else if !searchResult.isLoadedNearMessages(for: messageId),
                            SceytChatUIKit.shared.chatClient.connectionState == .connected {
                    searchDirection = .prev
                    scrollToMessageIdIfSearching = messageId
                    isSearchResultsLoading = true
                    loadNearMessagesOfSearchMessage(id: messageId) {[weak self] error in
                        self?.isSearchResultsLoading = false
                        if let self, error == nil {
                            self.searchResult.setLoadedNearMessages(messageId: messageId)
                            self.searchResult.prev()
                        }
                    }
                }
            }
        }
    }
    
    open func findNextSearchedMessage() {
        guard let messageId = searchResult.nextItem()
        else {
            logger.verbose("find next searched message - message id not find")
            return
        }
        if let (index, indexPath) = cachePosition(messageId: messageId) {
            searchResult.next()
            scroll(to: indexPath, messageId: messageId)
            updateLastNavigatedIndexPath(indexPath: indexPath)
            if index < 5 {
                loadPrevMessages(before: messageId)
            }
        } else {
            let sectionsCount = numberOfSections
            scrollToMessageIdIfSearching = messageId
            searchDirection = .next
            isSearchResultsLoading = true
            bumpNavigationGeneration(reason: "search next → \(messageId)")
            messageObserver.restartToNear(at: messageId) {[weak self] isDone in
                guard let self else { return }
                self.isSearchResultsLoading = false
                if isDone {
                    self.searchResult.next()
                    self.loadNearMessages(messageId: messageId)
                } else {
                    if !searchResult.isLoadedNearMessages(for: messageId),
                                SceytChatUIKit.shared.chatClient.connectionState == .connected {
                        scrollToMessageIdIfSearching = messageId
                        searchDirection = .next
                        isSearchResultsLoading = true
                        loadNearMessagesOfSearchMessage(id: messageId) {[weak self] error in
                            self?.isSearchResultsLoading = false
                            if let self, error == nil {
                                self.searchResult.setLoadedNearMessages(messageId: messageId)
                                self.searchResult.next()
                            }
                        }
                    }
                }
            }
        }
        
        if !isSearchResultsLoading,
           searchResult.currentIndex == searchResult.cacheCount - Int(searchResult.searchQueryLimit) / 2 {
            isSearchResultsLoading = true
            searchResult.loadNextMessages({ [weak self] messages, _ in
                self?.isSearchResultsLoading = false
                guard let messages
                else { return }
                self?.updateSearchedMessageFromDatabase(messages: messages) {[weak self] chatMessages in
                    guard let self
                    else { return }
                    self.searchResult.addCache(items: chatMessages.map { $0.id }.reversed())
                }
            })
        }
    }
    
    open func findReplayedMessage(messageId: MessageId) {
        guard messageId != 0 else { return }
        if let (index, indexPath) = cachePosition(messageId: messageId) {
            // Arming bumps the generation even here, so an older jump still loading
            // over the network cannot land after this synchronous scroll.
            armRepliedNavigation(messageId)
            scroll(to: indexPath, messageId: messageId)
            scrollToRepliedMessageId = 0
            updateLastNavigatedIndexPath(indexPath: indexPath)
            if index < 5 {
                loadPrevMessages(before: messageId)
            }
            return
        }
        if replyNearLoadInFlight == messageId, scrollToRepliedMessageId == messageId {
            // The same target, tapped again while its load is in flight: it will land.
            return
        }
        if replyNearLoadInFlight != 0 {
            // The SDK's message query is single-flight: a second load now would be
            // rejected as "query in progress", and a jump that neither loads nor bails
            // strands the user. Park it — latest wins — and arm its target so the load in
            // flight knows it has been superseded and lands nothing.
            armRepliedNavigation(messageId)
            pendingReplyJumpMessageId = messageId
            return
        }
        let token = armRepliedNavigation(messageId)
        replyNearLoadInFlight = messageId
        // The jump is user-initiated (a tap on the quoted bubble), so every way it can
        // fail has to reach the user — a load error left unreported is a tap that
        // visibly does nothing.
        loadNearMessagesOfRepliedMessage(id: messageId) { [weak self] messages, error in
            guard let self else { return }
            self.replyNearLoadInFlight = 0
            // Whatever happened to this jump, the one parked behind it gets its turn.
            defer { self.drainPendingReplyJumpIfNeeded() }
            // Superseded while loading: a newer navigation owns the list now.
            guard token == self.navigationGeneration else { return }
            if let error {
                self.handleRepliedMessageNavigationFailure(messageId: messageId, error: error)
                return
            }
            guard messages?.first(where: { $0.id == messageId }) != nil else {
                // The backend answered, but the parent is not in the window it
                // returned — deleted, or no longer visible to this user. There is
                // no error object to show; just release the pending navigation so
                // the next tap is not blocked by stale state.
                self.clearPendingRepliedMessageNavigation(messageId: messageId)
                return
            }
            // The one re-anchor of this jump. `shouldProceed` is asked again after the
            // observer's own async range lookup, closing the gap between this check
            // and the restart itself.
            self.messageObserver.restartToNear(
                at: messageId,
                done: { [weak self] isDone in
                    guard let self, token == self.navigationGeneration else { return }
                    if !isDone {
                        self.clearPendingRepliedMessageNavigation(messageId: messageId)
                    }
                },
                shouldProceed: { [weak self] in
                    guard let self else { return false }
                    return token == self.navigationGeneration
                }
            )
        }
    }

    /// Releases the pending replied-message navigation and surfaces `error`.
    /// `scrollToRepliedMessageId` is armed for the whole async load; leaving it set
    /// after a failure both blocks link-preview updates and makes the next unrelated
    /// change event scroll to a message the user never reached.
    open func handleRepliedMessageNavigationFailure(messageId: MessageId, error: Error) {
        clearPendingRepliedMessageNavigation(messageId: messageId)
        // A jump the user superseded by tapping again is not a failure to report. Every
        // message load shares one `MessageListQuery`, so a second tap arriving while the
        // first load is still in flight is rejected purely for being second — the user did
        // nothing wrong, and an alert for it is noise on top of a jump that was already
        // being replaced. Releasing the pending navigation above is the whole remedy.
        guard !error.isQueryInProgress else {
            return
        }
        logger.errorIfNotNil(error, "[ReplyNavigation] load near messages of replied message \(messageId)")
        event = .showError(error)
    }

    open func clearPendingRepliedMessageNavigation(messageId: MessageId) {
        guard scrollToRepliedMessageId == messageId else { return }
        scrollToRepliedMessageId = 0
    }
    
    /// Finds and navigates to an unread mention message, loading it if necessary
    open func findUnreadMentionMessage(messageId: MessageId) {
        guard messageId != 0 else { return }
        // Same identity rules as a reply jump: this navigation supersedes any other.
        scrollToRepliedMessageId = 0
        pendingReplyJumpMessageId = 0
        scrollToUnreadMentionMessageId = messageId
        let token = bumpNavigationGeneration(reason: "mention → \(messageId)")
        if let (index, indexPath) = cachePosition(messageId: messageId) {
            scroll(to: indexPath, messageId: messageId)
            updateLastNavigatedIndexPath(indexPath: indexPath)
            handleMentionNavigated(messageId: messageId)
            if index < 5 {
                loadPrevMessages(before: messageId)
            }
            return
        }
        
        // Load messages around the unread mention
        messageObserver
            .loadRangeProvider
            .fetchLoadRanges(
                channelId: channel.id,
                messageId: messageId)
        {[weak self] ranges in
            guard let self, token == self.navigationGeneration else { return }
            if !ranges.isEmpty {
                self.messageObserver.restartToNear(
                    at: messageId,
                    done: { [weak self] isDone in
                        guard let self, token == self.navigationGeneration else { return }
                        if !isDone {
                            self.loadNearMessagesOfUnreadMention(id: messageId)
                        }
                    },
                    shouldProceed: { [weak self] in
                        guard let self else { return false }
                        return token == self.navigationGeneration
                    }
                )
            } else {
                self.loadNearMessagesOfUnreadMention(id: messageId)
            }
        }
    }
    
    open func updateSearchedMessageFromDatabase(
        messages: [Message],
        completion: @escaping ([ChatMessage]) -> Void) {
            ChannelMessageProvider
                .updateFromDatabase(
                    messages: messages,
                    sortDescriptors: messageObserver.sortDescriptors
                ) {
                    completion($0 ?? [])
                }
        }
    
    open func indexPathOf(messageId: MessageId) -> IndexPath? {
        guard let indexPath = messageObserver.indexPath({ message in
            return message.id == messageId
        }) else { return nil }
        return indexPath
    }
    
    open func cachePosition(messageId: MessageId) -> (Int, IndexPath)? {
        var index = 0
        guard let indexPath = messageObserver.indexPath({ message in
            index += 1
            return message.id == messageId
        }) else { return nil }
        return (index, indexPath)
    }
    
    open func scroll(to indexPath: IndexPath, messageId: MessageId) {
        event = .scrollAndSelect(indexPath: indexPath, messageId: messageId, mode: nil)
    }
    
    //MARK: Link preview
    open func updateLinkPreviewsForLayoutModelIfNeeded(model: MessageLayoutModel) {
        guard scrollToRepliedMessageId == 0,
              scrollToMessageIdIfSearching == 0
        else { return }
        let matches = DataDetector.matches(text: model.message.body)
        guard !matches.isEmpty
        else { return }
        if let linkPreviews = model.linkPreviews {
            for preview in linkPreviews where preview.isThumbnailData {
                let link = preview.url
                if let md = linkMetadataProvider.metadata(for: link) {
                    provider.storeLinkMetadata(md, to: model.message)
                } else {
                    guard let metadata = preview.metadata
                    else { return }
                    guard (metadata.image == nil || metadata.isThumbnailData)
                    else { return }
                    if let imageUrl = metadata.imageUrl {
                        linkMetadataProvider.downloadImagesIfNeeded(linkMetadata: metadata) { [weak self] in
                            self?.provider.storeLinkMetadata(metadata, to: model.message)
                        }
                    } else {
                        let hasImageOriginalSize = (preview.imageOriginalSize.map { $0 != .zero } ?? false)
                        linkMetadataProvider.fetch(
                            url: link,
                            loadFromNetworkIfMissing: hasImageOriginalSize
                        ) { [weak self] result in
                            guard let self else { return }
                            switch result {
                            case .success(let data):
                                logger.verbose("Successfully loaded link Open Graph data mid: \(model.message.id) link: \(link), imageUrl: \(data.imageUrl) image: \(data.image)")
                                self.provider.storeLinkMetadata(data, to: model.message)
                            case .failure(let error):
                                logger.verbose("Failed to load link Open Graph data error: \(error)")
                            }
                        }
                    }
                }
            }
        } else if let first = model.linkAttachments.first,
                  let link = URL(string: first.attachment.url)?.normalizedURL {
            if let md = linkMetadataProvider.metadata(for: link) {
                provider.storeLinkMetadata(md, to: model.message)
            } else {
                guard !linkMetadataProvider.isFetching(url: link)
                else { return }
                let hasImageOriginalSize = (first.linkMetadata?.imageOriginalSize.map { $0 != .zero } ?? false)
                linkMetadataProvider.fetch(
                    url: link,
                    loadFromNetworkIfMissing: hasImageOriginalSize
                ) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .success(let data):
                        logger.verbose("Successfully loaded link Open Graph data mid: \(model.message.id) link: \(link), imageUrl: \(data.imageUrl) image: \(data.image)")
                        self.provider.storeLinkMetadata(data, to: model.message)
                    case .failure(let error):
                        logger.verbose("Failed to load link Open Graph data error: \(error)")
                    }
                }
            }
        }
    }
    
    //MARK: View
    open func select(
        message: ChatMessage,
        for action: MessageAction
    ) {
        selectedMessageForAction = (message, action)
    }
    
    open func removeSelectedMessage() {
        selectedMessageForAction = nil
    }
    
    open func separatorDateForMessage(at indexPath: IndexPath, with appearance: ChannelViewController.DateSeparatorView.Appearance) -> String? {
        let firstPath = IndexPath(row: 0, section: indexPath.section)
        guard let current = message(at: firstPath) else { return nil }
        
        guard indexPath.section > 0,
              let prev = message(at: .init(row: 0,
                                           section: indexPath.section - 1)) else {
            return appearance.dateFormatter.format(current.createdAt)
        }
        
        let calendar = Calendar.current
        let date = !calendar.isDate(prev.createdAt,
                                    equalTo: current.createdAt,
                                    toGranularity: .day) ? current.createdAt : nil
        if let date {
            return appearance.dateFormatter.format(date)
        }
        return nil
    }
    
    open var isThread: Bool {
        threadMessage != nil
    }
    
    open var isBlocked: Bool {
        guard channel.channelType == .direct,
                let members = channel.members,
              !members.isEmpty,
              !channel.isSelfChannel
        else { return false }
        return members.filter({ $0.blocked }).count >= members.count - 1 //except current user
    }
    
    open func canShowInfo(model: MessageLayoutModel) -> Bool {
        !model.message.incoming &&
        model.channel.channelType == .group
    }
    
    open func canEdit(model: MessageLayoutModel) -> Bool {
        !model.message.incoming &&
        model.message.state != .deleted &&
        (model.messageDeliveryStatus == .pending || Date().timeIntervalSince1970 - model.message.createdAt.timeIntervalSince1970 < SceytChatUIKit.shared.config.messageEditTimeout)
    }
    
    open func canReport(model: MessageLayoutModel) -> Bool {
        model.message.incoming
    }
    
    open func canDelete(model: MessageLayoutModel) -> Bool {
        !model.message.incoming
    }
    
    open func canShare(model: MessageLayoutModel) -> Bool {
        model.message.state != .deleted &&
        model.message.deliveryStatus != .pending &&
        model.messageDeliveryStatus != .pending
    }
    
    open func canReply(model: MessageLayoutModel) -> Bool {
        model.message.state != .deleted && !model.contentOptions.contains(.unsupported)
    }

    open func canSwipeToReply(model: MessageLayoutModel) -> Bool {
        guard canReply(model: model) else { return false }
        // Media and file messages don't support the swipe-to-reply gesture while they are still being sent.
        if !model.contentOptions.isDisjoint(with: [.image, .file]) {
            return model.message.deliveryStatus != .pending && model.messageDeliveryStatus != .pending
        }
        return true
    }

    // MARK: view titles
    open func getTitleForHeader(with appearance: ChannelViewController.HeaderView.Appearance) -> String {
        (isThread ?
         SceytChatUIKit.shared.formatters.userNameFormatter.format(threadMessage!.user) :
            appearance.titleFormatter.format(channel))
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    open func getSubtitleForHeader(with appearance: ChannelViewController.HeaderView.Appearance) -> String {
        if channel.isSelfChannel {
            return L10n.Channel.Self.hint
        }
        let memberCount = (isThread ||
                           channel.isDirect) ? 0 : channel.memberCount
        
        return appearance.subtitleFormatter.format(channel)
    }
        
    open var draftMessage: NSAttributedString? {
        channel.draftMessage
    }
    
    private func isUpdateForView(channel: ChatChannel) -> Bool {
        if channel.subject != self.channel.subject {
            return true
        }
        if channel.memberCount != self.channel.memberCount {
            return true
        }
        if channel.userRole != self.channel.userRole {
            return true
        }
        if channel.isDirect {
            if let p1 = channel.peer, let p2 = self.channel.peer {
                if p1 !~= p2 {
                    return true
                }
                return false
            }
            return true
        }
        return false
        
    }
    
    //MARK: ChatClient delegate: Channel events
    open func channel(_ channel: Channel, didReceive channelEvent: ChannelEvent) {
        channelEvent.user
        switch channelEvent.name {
        case ChannelEvent.startTyping:
            handleChannel(channel, didStartTyping: channelEvent.user)
        case ChannelEvent.stopTyping:
            handleChannel(channel, didStopTyping: channelEvent.user)
        case ChannelEvent.startRecording:
            handleChannel(channel, didStartRecording: channelEvent.user)
        case ChannelEvent.stopRecording:
            handleChannel(channel, didStopRecording: channelEvent.user)
        default:
            break
        }
    }
    
    //MARK: Channel typing event handlers
    open func handleChannel(_ channel: Channel, didStartTyping user: User) {
        guard self.channel.id == channel.id,
              user.id != SceytChatUIKit.shared.currentUserId
        else { return }
        
        event = .typing(isTyping: true, user: .init(user: user))
        peerPresence = user.presence
        schedulers[user.id]?.stop()
        schedulers[user.id] = nil
        schedulers[user.id] = Scheduler.new(deadline: .now() + 3) { [weak self] _ in
            guard let self else { return }
            self.schedulers[user.id] = nil
            self.event = .typing(isTyping: false, user: .init(user: user))
        }
    }
    
    open func handleChannel(_ channel: Channel, didStopTyping user: User) {
        guard self.channel.id == channel.id,
              user.id != SceytChatUIKit.shared.currentUserId
        else { return }
        event = .typing(isTyping: false, user: .init(user: user))
        peerPresence = user.presence
        schedulers[user.id]?.stop()
        schedulers[user.id] = nil
    }
    
    //MARK: Channel recording event handlers
    open func handleChannel(_ channel: Channel, didStartRecording user: User) {
        guard self.channel.id == channel.id,
              user.id != SceytChatUIKit.shared.currentUserId
        else { return }
        
        event = .recording(isRecording: true, user: .init(user: user))
        peerPresence = user.presence
        schedulers[user.id]?.stop()
        schedulers[user.id] = nil
        schedulers[user.id] = Scheduler.new(deadline: .now() + 3) { [weak self] _ in
            guard let self else { return }
            self.schedulers[user.id] = nil
            self.event = .recording(isRecording: false, user: .init(user: user))
        }
    }
    
    open func handleChannel(_ channel: Channel, didStopRecording user: User) {
        guard self.channel.id == channel.id,
              user.id != SceytChatUIKit.shared.currentUserId
        else { return }
        event = .recording(isRecording: false, user: .init(user: user))
        peerPresence = user.presence
        schedulers[user.id]?.stop()
        schedulers[user.id] = nil
    }
    
    // MARK: ChatClient delegate
    
    open func chatClient(_ chatClient: ChatClient, didChange state: ConnectionState, error: SceytError?) {
        logger.info("[BugFix][CONN] connection state → \(state), error: \(error.map { "\($0)" } ?? "nil"), deferredTailAnchor: \(loadLastMessagesAfterConnect)")
        if state == .connected {
            lastLoadNextMessageId = 0
            lastLoadNextMessageId = 0
            if loadLastMessagesAfterConnect {
                logger.info("[BugFix][CONN] connected — running deferred tail anchor (loadLastMessages)")
                loadLastMessages()
                loadLastMessagesAfterConnect = false
            }
            // Every (re)connection, not just the first: pin and unpin events that landed while
            // this device was offline were dropped, and a sweep is the only way to learn about
            // them. Same reason `syncChannels` runs on connect. The per-channel guard in
            // `SyncService` collapses this when a sweep is already in flight.
            syncPinnedMessages()
            // A sync usually follows (re)connection after a DB wipe; resolve a stale local
            // direct placeholder to the real synced channel as soon as it lands in the DB.
            reconcileDirectChannelAfterSyncIfNeeded()
        }
        event = .connection(state: state)
    }
    
    //MARK: private section
    
    private var alreadyMarkedAsRead = false
    private func markAsReadIfNeeded() {
        guard !alreadyMarkedAsRead,
              channel.newMessageCount == 0,
              channel.unread
        else { return }
        alreadyMarkedAsRead = true
        markChannelAs(read: true)
    }
    
    @objc
    private func didUpdateLocalChannelNotification(_ notification: Notification) {
        if let userInfo = notification.userInfo,
           let channelId = userInfo["localChannelId"] as? ChannelId,
           let channel = userInfo["channel"] as? ChatChannel,
           channelId == self.channel.id {
            updateLocalChannel(channel)
        }
    }

    @objc
    private func didFinishChannelsSyncNotification(_ notification: Notification) {
        reconcileDirectChannelAfterSyncIfNeeded()
    }

    /// When the screen was opened on a local direct placeholder (hashed id, `unsynched`) before
    /// the sync service stored the real server channel, the channel observer (keyed on the stale
    /// id) never fires. Re-resolve the real synced channel by peer user and swap to it.
    private func reconcileDirectChannelAfterSyncIfNeeded() {
        guard channel.isDirect else { return }   // only direct channels can be matched by peer
        guard channel.unSynched else { return }  // only the local placeholder is stale
        guard let peerId = channel.peer?.id else { return }

        let staleId = channel.id
        channelProvider.getSyncedDirectChannel(peerId: peerId, excludingChannelId: staleId) { [weak self] resolved in
            guard let self, let resolved else { return }
            guard resolved.id != self.channel.id, !resolved.unSynched else { return }
            self.updateLocalChannel(resolved) { [weak self] in
                guard let self else { return }
                // Sync only stored the synced channel's last message locally; pull the
                // preceding history from the server, mirroring a fresh channel open.
                if self.chatClient.connectionState == .connected {
                    self.loadLastMessages()
                } else {
                    self.loadLastMessagesAfterConnect = true
                }
            }
        }
    }
    
    private func updateLocalChannel(_ channel: ChatChannel, completion: (() -> Void)? = nil) {
        logger.verbose("[MESSAGE SEND] sendUserMessage updateLocalChannel start")
        DispatchQueue.main.async { [weak self] in // why main queue?
            logger.verbose("[MESSAGE SEND] sendUserMessage updateLocalChannel start main queue entered")
            defer {
                completion?()
            }
            guard let self
            else { return }
            self.channel = channel
            self.provider = Components.channelMessageProvider.init(
                channelId: channel.id,
                threadMessageId: self.threadMessage?.id
            )
            self.provider.queryLimit = Self.messagesFetchLimit
            self.messageSender = Components.channelMessageSender
                .init(channelId: channel.id, threadMessageId: self.threadMessage?.id)
            self.messageMarkerProvider = Components.channelMessageMarkerProvider.init(channelId: channel.id)
            
            self.channelProvider = Components.channelProvider
                .init(channelId: channel.id)
            self.messageObserver.stopObserver()
            self.channelObserver.stopObserver()
            self.messageObserver = createMessageObserver()
            isRestartingMessageObserver = .reload

            updateChannelObserver()
            startDatabaseObserver {[weak self] in
                self?.isRestartingMessageObserver = .none
            }
            for model in self.layoutModels.values {
                model.replace(channel: channel)
            }
        }
    }

    private func updateChannelObserver(){
        channelObserver = DatabaseObserver<ChannelDTO, ChatChannel>(
            request: ChannelDTO.fetchRequest()
                .fetch(predicate: .init(format: "id == %lld", channel.id))
                .sort(descriptors: [.init(keyPath: \ChannelDTO.sortingKey, ascending: false)]),
            context: SceytChatUIKit.shared.database.viewContext
        ) { $0.convert() }
    }

    private func messagesCount(after id: MessageId) -> Int {
        let afterPredicate = messageObserver.fetchPredicate
            .and(predicate: .init(format: "id > %lld", lastDisplayedMessageId))
        let afterCount = messageObserver.totalCountOfItems(predicate: afterPredicate)
        return afterCount
    }
    
    private func findPrevIndexPath(
        current indexPath: IndexPath,
        cache: LazyDatabaseObserver<MessageDTO, ChatMessage>.Cache) -> IndexPath? {
            guard cache.indices.contains(indexPath.section)
            else { return nil }
            if indexPath.item > 0 {
                return .init(item: indexPath.item - 1, section: indexPath.section)
            } else if indexPath.section > 0 {
                var section = indexPath.section - 1
                while section >= 0 {
                    let nm = cache[section].count
                    if nm > 0 {
                        return .init(item: nm - 1, section: section)
                    }
                    section -= 1
                }
            }
            return nil
        }
    
    open func directChannel(userId: String, completion: ((ChatChannel?, Error?) -> Void)? = nil) {
        guard let me = SceytChatUIKit.shared.currentUserId else { return }
        guard userId != me else { return }
        
        channelProvider
            .getLocalChannel(
                type: SceytChatUIKit.shared.config.channelTypesConfig.direct,
                userId: userId) { channel in
                    if let channel {
                        completion?(channel, nil)
                    } else {
                        self.channelCreator
                            .createLocalChannelByMembers(
                                type: SceytChatUIKit.shared.config.channelTypesConfig.direct,
                                members: [userId, me].map { ChatChannelMember(id: $0, roleName: SceytChatUIKit.shared.config.memberRolesConfig.owner)},
                                completion: completion
                            )
                    }
                }
    }
    
    open func directChannel(user: ChatUser,
                            completion: ((ChatChannel?, Error?) -> Void)? = nil) {
        guard let me = SceytChatUIKit.shared.currentUserId else { return }
        guard user.id != me else { return }
        
        channelProvider
            .getLocalChannel(
                type: SceytChatUIKit.shared.config.channelTypesConfig.direct,
                userId: user.id) { channel in
                    if let channel {
                        completion?(channel, nil)
                    } else {
                        let member = ChatChannelMember(
                            user: user,
                            roleName: SceytChatUIKit.shared.config.memberRolesConfig.owner
                        )
                        self.channelCreator
                            .createLocalChannelByMembers(
                                type: SceytChatUIKit.shared.config.channelTypesConfig.direct,
                                members: [ChatChannelMember(id: me, roleName: SceytChatUIKit.shared.config.memberRolesConfig.owner), member],
                                completion: completion
                            )
                    }
                }
    }
    
    open func user(id: UserId,
                   completion: @escaping ((ChatUser) -> Void)) {
        Components.userProvider.init()
            .fetch(userIds: [id]) {
                completion($0.first ?? ChatUser(id: id))
            }
    }
    
    open func didChangeSelection(for indexPath: IndexPath) {
        guard isEditing, let model = layoutModel(at: indexPath)
        else { return }
        if selectedMessages.contains(model) {
            selectedMessages.remove(model)
        } else if selectedMessages.count < SceytChatUIKit.shared.config.messageMultiselectLimit {
            selectedMessages.insert(model)
        }
    }
}

public extension ChannelViewModel {

    /// Vertical spacing (top content inset, in points) applied between message
    /// cells by `updateMessageContentInsets(for:at:prevModel:prevIndexPath:)`.
    /// Override these statics at app startup to customize message list spacing.
    enum Layouts {
        /// Spacing above a message when it, or the message above it, is a system message.
        public static var systemMessageSpacing: CGFloat = 8
        /// Spacing above a message whose direction matches the message above it
        /// (both incoming or both outgoing).
        public static var sameSenderSpacing: CGFloat = 4
        /// Spacing above a message whose direction differs from the message above it.
        public static var differentSenderSpacing: CGFloat = 8
        /// Spacing above the first message in a day section.
        public static var firstMessageSpacing: CGFloat = 8
    }

    enum MessageAction {
        case edit
        case reply
        case forward
    }
    
    enum SearchDirection {
        case none
        case next
        case prev
    }
    
    enum MessageType: String {
        case text
        case media
        case file
        case link
        case view_once
    }
    
    enum AttachmentType: String {
        case image
        case video
        case voice
        case file
        case link
        
        init(url: URL) {
            if url.isImage {
                self = .image
            } else if url.isAudio {
                self = .voice
            } else if url.isVideo {
                self = .video
            } else if url.isFileURL {
                self = .file
            } else {
                self = .link
            }
        }
    }
    
    enum Event {
        case update(paths: CollectionUpdateIndexPaths)
        case updateDeliveryStatus(model: MessageLayoutModel, indexPath: IndexPath)
        case reload([IndexPath])
        case reloadData
        case reloadDataAndScrollToBottom
        /// Full data reload that must NOT move the viewport: emitted for
        /// mid-session observer restarts (send tail-lag rebuilds, sync window
        /// recalculations, channel-reconciliation observer swaps) whose fresh
        /// snapshot re-delivers `isInitial` while the user may be reading
        /// anywhere in the history.
        case reloadDataAndKeepPosition
        case reloadDataAndScroll(indexPath: IndexPath, animated: Bool, pos: CollectionView.ScrollPosition)
        case reloadDataAndSelect(indexPath: IndexPath, messageId: MessageId)
        case scrollAndSelect(indexPath: IndexPath, messageId: MessageId, mode: MessageCell.HighlightMode?)
        case didSetUnreadIndexPath(indexPath: IndexPath)
        case typing(isTyping: Bool, user: ChatUser)
        case recording(isRecording: Bool, user: ChatUser)
        case changePresence(userPresence: UserPresence)
        case updateChannel
        case showNoMessage
        case connection(state: ConnectionState)
        case close
        case pumpPrevPagination
        case providerFinishedPrevPagination(beforeMessageId: MessageId)
        case showError(Error)
        /// The channel's live pins changed — membership, order, or a preview snapshot.
        case updatePinnedMessages([PinnedMessage])
    }
}

private extension ChannelViewModel {
    enum DataReloadingType {
        case none, reload, reloadToLatestState, reloadAndSelect
    }
}

public extension ChannelViewModel {

    struct Key: Equatable, Hashable {
        private let id: MessageId
        private let tid: Int64

        public init(message: ChatMessage) {
            id = message.id
            tid = message.tid
        }

        public init(messageId: MessageId) {
            id = messageId
            tid = 0
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            if lhs.tid != 0, rhs.tid != 0 {
                return lhs.tid == rhs.tid
            }
            return lhs.id == rhs.id
        }

        public func hash(into hasher: inout Hasher) {
            if tid != 0 {
                hasher.combine(tid)
            } else if id > 0 {
                hasher.combine(id)
            }
        }
    }

    /// Stable identifier for a section in the snapshot. Wraps whatever the
    /// observer's `sectionNameKeyPath` yields (today: an `Int` representing
    /// the start-of-day Unix timestamp from `MessageDTO.daySectionIdentifier`).
    /// Two sections compare equal when their underlying day identifier is the
    /// same, which lets the diff treat them as the same section across
    /// snapshots even if their position shifted.
    struct SectionId: Hashable {
        public let name: AnyHashable

        public init(name: AnyHashable) {
            self.name = name
        }
    }

    // MARK: - Unread Mentions Navigation

    /// Navigates to the next unread mention message
    public func navigateToNextUnreadMention() async {
        guard let messageId = await unreadMentionsManager.getNextUnreadMentionId() else {
            // No unread mentions available
            DispatchQueue.main.async { [weak self] in
                self?.showNoUnreadMentionsMessage()
            }
            return
        }

        await MainActor.run { [weak self] in
            self?.navigateToMessage(messageId: messageId, isUnreadMention: true)
        }
    }

    /// Navigates to a specific message, handling loading if needed
    private func navigateToMessage(messageId: MessageId, isUnreadMention: Bool = false) {
        if let indexPath = indexPathOf(messageId: messageId) {
            event = .scrollAndSelect(indexPath: indexPath, messageId: messageId, mode: isUnreadMention ? .mention : nil)
            // Mark as navigated if this is an unread mention
            if isUnreadMention {
                handleMentionNavigated(messageId: messageId)
            }
        } else {
            self.searchDirection = .none
            // Message not loaded, need to load it
            if isUnreadMention {
                findUnreadMentionMessage(messageId: messageId)
            } else {
                findReplayedMessage(messageId: messageId)
            }
        }
    }

    /// Handles when a mention has been navigated to by the user
    private func handleMentionNavigated(messageId: MessageId) {
        // Mark this mention as navigated
        unreadMentionsManager.markMentionAsNavigated(messageId)
        
        // Check if we should mark mentions as read and update count
        Task {
            await checkAndMarkMentionsAsRead()
        }
    }
    
    /// Checks if mentions should be marked as read and updates the count
    private func checkAndMarkMentionsAsRead() async {
        // Get current navigated count before clearing
        let navigatedCount = unreadMentionsManager.navigatedMentionsCount

        if navigatedCount > 0 {
            await MainActor.run { [weak self] in
                guard let self else { return }
                
                // Mark navigated mentions as read using the provider
                let _ = unreadMentionsManager.markNavigatedMentionsAsRead()

                newMentionCount = UInt64(unreadMentionsManager.remainingUnreadMentionsCount)
            }
        }
    }

    /// Updates mention count after messages are successfully marked as displayed
    private func updateMentionCountAfterMarkingDisplayed(messages: [ChatMessage]) {
        // Deduction already happened optimistically when the messages appeared on
        // screen; this just reconciles in case a path skipped it. Idempotent.
        DispatchQueue.main.async { [weak self] in
            self?.deductDisplayedUnreadMentions(messages)
        }
    }

    /// Deducts mentions the user is already looking at from `newMentionCount`
    /// without waiting for the displayed-marker server round trip, so the badge
    /// never lingers (or shows at all) for messages visible on screen.
    /// Main-thread only. Idempotent per message id.
    open func deductDisplayedUnreadMentions(_ messages: [ChatMessage]) {
        guard newMentionCount > 0 else { return }
        let currentUserId = SceytChatUIKit.shared.currentUserId
        let mentionedMessages = messages.filter { message in
            message.incoming &&
            !displayedMentionMessageIds.contains(message.id) &&
            message.mentionedUsers?.contains(where: { $0.id == currentUserId }) == true
        }
        guard !mentionedMessages.isEmpty else { return }

        for message in mentionedMessages {
            displayedMentionMessageIds.insert(message.id)
            unreadMentionsManager.removeMention(message.id)
        }

        if isUnreadMentionsCacheLoaded {
            newMentionCount = UInt64(unreadMentionsManager.remainingUnreadMentionsCount)
        } else {
            // Cache fetch still in flight: deduct locally, counting only mentions
            // that are actually unread so already-read mentions scrolled past
            // don't drain the seeded server count.
            let deducted = UInt64(mentionedMessages.filter { $0.id > channel.lastDisplayedMessageId }.count)
            newMentionCount = newMentionCount >= deducted ? newMentionCount - deducted : 0
        }
    }

    /// Reconciles the freshly fetched unread-mentions cache with mentions the user
    /// already saw on screen while the fetch was in flight, then republishes the count.
    private func reconcileUnreadMentionsCacheAfterLoad() {
        isUnreadMentionsCacheLoaded = true
        // If the fetch yielded nothing and nothing was seen on screen (e.g. offline),
        // keep the server-seeded count instead of zeroing the badge.
        guard unreadMentionsManager.hasUnreadMentions || !displayedMentionMessageIds.isEmpty
        else { return }
        for id in displayedMentionMessageIds {
            unreadMentionsManager.removeMention(id)
        }
        newMentionCount = UInt64(unreadMentionsManager.remainingUnreadMentionsCount)
    }

    /// Resets unread mentions cache when mention count becomes 0
    public func resetUnreadMentionsIfNeeded() {
        // Don't reset the cache based on newMentionCount
        // The cache represents mentions we're currently navigating through
        // It should only be cleared when explicitly refreshing or when truly exhausted
        // newMentionCount represents server state, cachedUnreadMentionIds is local navigation state
        logger.debug("[resetUnreadMentionsIfNeeded] Called with newMentionCount: \(newMentionCount), but NOT resetting cache")
    }
    
        /// Shows a message when no unread mentions are available
    private func showNoUnreadMentionsMessage() {
        // Send an event to notify UI that there are no unread mentions
        // The ViewController can listen to this and show an alert
        logger.debug("No unread mentions available")

        // Also check if we have any navigated mentions that should be marked as read
        let navigatedCount = unreadMentionsManager.navigatedMentionsCount
        if navigatedCount > 0 {
            Task {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    
                    // Mark any remaining navigated mentions as read
                    let _ = unreadMentionsManager.remainingUnreadMentionsCount
                    newMentionCount = UInt64(unreadMentionsManager.remainingUnreadMentionsCount)
                }
            }
        }
    }
    
    // MARK: - Real-time Mention Handling
    
    /// Handles when a new message mentioning the current user is received
    public func handleNewMentionMessage(_ message: ChatMessage) {
        guard message.incoming,
              message.mentionedUsers?.contains(where: { $0.id == SceytChatUIKit.shared.currentUserId }) == true,
              // Already on screen (cell displayed before this event arrived) —
              // don't re-add it and flash the badge for a visible message.
              !displayedMentionMessageIds.contains(message.id)
        else { return }

        // Add to unread mentions cache
        unreadMentionsManager.addNewMention(message.id)
        
        // Update the UI count on main thread
        DispatchQueue.main.async {
            self.newMentionCount = UInt64(self.unreadMentionsManager.remainingUnreadMentionsCount)
        }
    }

    /// Handles when a message mentioning the current user is deleted
    /// Note: This should only be called when we already know the message had mentions
    public func handleDeletedMentionMessage(_ message: ChatMessage) {
        logger.debug("ChannelViewModel handling deleted mention: \(message.id)")
        
        // Remove from unread mentions cache
        unreadMentionsManager.removeMention(message.id)
        
        // Update the UI count on main thread (ensure it doesn't go below 0)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.newMentionCount = UInt64(self.unreadMentionsManager.remainingUnreadMentionsCount)
            logger.debug("Removed deleted mention: \(message.id), new count: \(self.newMentionCount)")
        }
    }

    /// Handles when a message mentioning the current user is edited
    public func handleEditedMentionMessage(_ message: ChatMessage, hadMentionBefore: Bool) {
        let hasMentionNow = message.mentionedUsers?.contains(where: { $0.id == SceytChatUIKit.shared.currentUserId }) == true

        logger.debug("ChannelViewModel handling edited mention: \(message.id), hadBefore: \(hadMentionBefore), hasNow: \(hasMentionNow)")

        if !hadMentionBefore && hasMentionNow {
            // Mention was added in edit
            unreadMentionsManager.addNewMention(message.id)
            DispatchQueue.main.async { [weak self] in
                self?.newMentionCount += 1
                logger.debug("Added mention in edit: \(message.id), new count: \(self?.newMentionCount ?? 0)")
            }
        } else if hadMentionBefore && !hasMentionNow {
            // Mention was removed in edit
            unreadMentionsManager.removeMention(message.id)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.newMentionCount = UInt64(self.unreadMentionsManager.remainingUnreadMentionsCount)
                logger.debug("Removed mention in edit: \(message.id), new count: \(self.newMentionCount)")
            }
        }
    }

    // MARK: - UnreadMentionsManagerDelegate

    public func unreadMentionsManager(_ manager: UnreadMentionsManager, didReceiveNewMention message: Message) {
        handleNewMentionMessage(.init(message: message, channelId: message.channelId))
    }
    
    public func unreadMentionsManager(_ manager: UnreadMentionsManager, didDeleteMention message: Message) {
        handleDeletedMentionMessage(.init(message: message, channelId: message.channelId))
    }
    
    public func unreadMentionsManager(_ manager: UnreadMentionsManager, didEditMention message: Message, hadMentionBefore: Bool) {
        handleEditedMentionMessage(.init(message: message, channelId: message.channelId), hadMentionBefore: hadMentionBefore)
    }
}
