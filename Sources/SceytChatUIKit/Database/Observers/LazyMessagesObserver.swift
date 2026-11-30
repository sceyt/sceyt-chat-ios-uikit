import Foundation
import CoreData
import SceytChat

open class LazyMessagesObserver: LazyDatabaseObserver<MessageDTO, ChatMessage> {
    
    public let defaultFetchPredicate: NSPredicate
    public var currentFetchPredicate: NSPredicate
    public private(set) var loadRangeProvider: LoadRangeProvider
    
    public let channelId: ChannelId

    /// Related-object changes that must reconfigure a message cell.
    ///
    /// `RelationshipKeyPathsObserver` resolves exactly **one** hop — it splits on `.` and
    /// walks the relationship's inverse — so every entry here has to be
    /// `MessageDTO.<toOneOrToMany>.<field>` with an inverse defined. A deeper path (a
    /// reply's `parent.attachments.filePath`, say) silently does nothing; those cases need
    /// an in-view backstop instead.
    ///
    /// Named rather than inlined so it can be asserted on in tests: forgetting to list a
    /// field here fails silently at runtime, with the cell simply never updating.
    public static let relationshipKeyPaths: [String] = [
        #keyPath(MessageDTO.attachments.status),
        #keyPath(MessageDTO.attachments.filePath),
        #keyPath(MessageDTO.user.avatarUrl),
        #keyPath(MessageDTO.user.firstName),
        #keyPath(MessageDTO.user.lastName),
        #keyPath(MessageDTO.parent.state),
        #keyPath(MessageDTO.bodyAttributes),
        #keyPath(MessageDTO.linkMetadatas),
        // Without these the bubble never repaints on pin/unpin.
        #keyPath(MessageDTO.pinDetails.isPinned),
        #keyPath(MessageDTO.pinDetails.pinnedUntil),
        #keyPath(MessageDTO.poll.votesPerOption),
        #keyPath(MessageDTO.poll.votes),
        #keyPath(MessageDTO.poll.ownVotes),
        #keyPath(MessageDTO.poll.closed)
    ]
    
    /// The rules for a message to belong in a channel's list, with no window bounds. Load
    /// windows are built on top of it (`listPredicate AND id-range`), and
    /// `shouldRemoveCachedItem(_:)` relies on it holding nothing but list rules.
    public static func listPredicate(channelId: ChannelId, now: Date = Date()) -> NSPredicate {
        let autoDeleteThreshold = now.addingTimeInterval(-60)
        return NSPredicate(
            format: "channelId == %lld AND repliedInThread == false AND replied == false AND unlisted == false AND (autoDeleteAt == nil OR autoDeleteAt > %@)",
            channelId,
            autoDeleteThreshold.bridgeDate
        )
    }

    public init(
        channelId: ChannelId,
        loadRangeProvider: LoadRangeProvider,
        itemCreator: @escaping (MessageDTO) -> ChatMessage
    ) {
        defaultFetchPredicate = Self.listPredicate(channelId: channelId)
        currentFetchPredicate = defaultFetchPredicate
        self.loadRangeProvider = loadRangeProvider
        self.channelId = channelId
        super.init(
            context: SceytChatUIKit.shared.database.backgroundReadOnlyObservableContext,
            sortDescriptors: [
                .init(keyPath: \MessageDTO.createdAt, ascending: true),
                .init(keyPath: \MessageDTO.id, ascending: true)
            ],
            sectionNameKeyPath: #keyPath(MessageDTO.daySectionIdentifier),
            fetchPredicate: defaultFetchPredicate,
            relationshipKeyPathsObserver: Self.relationshipKeyPaths,
            itemCreator: itemCreator
        )
    }
    
    /// `fetchPredicate` becomes `defaultFetchPredicate`, so it must hold list rules only (see
    /// `listPredicate(channelId:now:)`): a row failing it is taken off the list on refresh.
    public override init(
        context: NSManagedObjectContext,
        sortDescriptors: [NSSortDescriptor],
        sectionNameKeyPath: String? = nil,
        fetchPredicate: NSPredicate,
        relationshipKeyPathsObserver: [String]? = nil,
        itemCreator: @escaping (MessageDTO) -> ChatMessage,
        eventQueue: DispatchQueue = DispatchQueue.main
    ) {
        defaultFetchPredicate = fetchPredicate
        currentFetchPredicate = defaultFetchPredicate
        self.loadRangeProvider = .init()
        self.channelId = 0
        super.init(
            context: context,
            sortDescriptors: sortDescriptors,
            sectionNameKeyPath: sectionNameKeyPath,
            fetchPredicate: fetchPredicate,
            relationshipKeyPathsObserver: relationshipKeyPathsObserver,
            itemCreator: itemCreator,
            eventQueue: eventQueue
        )
    }
    
    /// A shown row leaves the list as soon as it breaks one of the list's own rules — not
    /// only when the row is finally deleted. `defaultFetchPredicate` holds exactly those
    /// rules (channel, not a thread reply, not a hidden reply-parent stub, not `unlisted`,
    /// not auto-deleted) and none of the window bounds: every load window is built as
    /// `defaultFetchPredicate AND id-range`, so a row that only fell outside the loaded
    /// window still passes it and is kept.
    ///
    /// Covers a delete for me waiting for the server (`unlisted`) and a parent stub
    /// hidden by a history clear (`replied`), plus any rule added to the predicate later.
    open override func shouldRemoveCachedItem(_ dto: MessageDTO) -> Bool {
        !defaultFetchPredicate.evaluate(with: dto)
    }

    // MARK: - Send order while the list is open

    /// Where a row sits in the list: `createdAt`, then `id` (the list's sort descriptors).
    struct PlaceKey: Comparable {
        let createdAt: Date
        let id: Int64

        init(createdAt: Date, id: Int64) {
            self.createdAt = createdAt
            self.id = id
        }

        init(_ dto: MessageDTO) {
            self.init(createdAt: dto.createdAt.bridgeDate, id: dto.id)
        }

        static func < (lhs: PlaceKey, rhs: PlaceKey) -> Bool {
            lhs.createdAt != rhs.createdAt ? lhs.createdAt < rhs.createdAt : lhs.id < rhs.id
        }
    }

    private let placeLock = NSLock()
    /// The key each shown row was placed with.
    private var placedKeys = [NSManagedObjectID: PlaceKey]()
    /// Own messages that keep the place they had before the server stamped them. Lives as long
    /// as this observer, so only while the channel is open; the database keeps the server's
    /// time, and a list opened again shows the server's order.
    private var keptKeys = [NSManagedObjectID: PlaceKey]()

    private func placingKey(_ dto: MessageDTO) -> PlaceKey {
        keptKeys[dto.objectID] ?? PlaceKey(dto)
    }

    private func shownKey(_ dto: MessageDTO) -> PlaceKey {
        placedKeys[dto.objectID] ?? placingKey(dto)
    }

    /// Rows in the list are compared by the key they were placed with: a refresh can change
    /// several rows in one save, and a row still waiting for its turn must not be compared by
    /// its new values while it sits at its old place.
    open override func compareForPlacing(_ dto: MessageDTO, with element: MessageDTO) -> ComparisonResult {
        placeLock.lock()
        defer { placeLock.unlock() }
        let lhs = placingKey(dto)
        let rhs = shownKey(element)
        if lhs < rhs { return .orderedAscending }
        if rhs < lhs { return .orderedDescending }
        return .orderedSame
    }

    open override func willPlace(_ dto: MessageDTO) {
        placeLock.lock()
        defer { placeLock.unlock() }
        placedKeys[dto.objectID] = placingKey(dto)
    }

    /// The user's messages stay in the order they were sent while the channel is open. Media is
    /// stamped by the server only once its upload lands, so a text sent after it is often
    /// stamped first; moving the media below that text is the server's order, shown the next
    /// time the channel is opened. An own row whose new time would take it past another own
    /// message keeps its place instead. A move past other people's messages only is kept: that
    /// is the server correcting this phone's clock.
    open override func willPlaceAgain(_ dto: MessageDTO, removedAt indexPath: IndexPath, from cache: Cache) {
        guard !dto.incoming else { return }
        placeLock.lock()
        defer { placeLock.unlock() }
        let objectID = dto.objectID
        guard keptKeys[objectID] == nil,
              let placed = placedKeys[objectID]
        else { return }
        let new = PlaceKey(dto)
        guard new != placed else { return }

        let rows = Array(cache.joined())
        var index = cache.prefix(indexPath.section).reduce(0) { $0 + $1.count } + indexPath.row
        var passesOwnMessage = false
        if placed < new {
            while index < rows.count, shownKey(rows[index]) < new {
                if !rows[index].incoming { passesOwnMessage = true; break }
                index += 1
            }
        } else {
            index -= 1
            while index >= 0, new < shownKey(rows[index]) {
                if !rows[index].incoming { passesOwnMessage = true; break }
                index -= 1
            }
        }
        if passesOwnMessage {
            keptKeys[objectID] = placed
        }
    }

    open func startObserver(
        initialMessageId: MessageId,
        lastMessageId: MessageId,
        fetchPredicate: NSPredicate? = nil,
        fetchLimit: Int,
        completion: (() -> Void)? = nil
    ) {
        if let fetchPredicate {
            self.currentFetchPredicate = fetchPredicate
        }
        loadRanges(for: initialMessageId) { [weak self] ranges in
            guard let self else {
                return
            }
            let messagesFromRangePredicate = defaultFetchPredicate
            var range = ranges.last
//            if lastMessageId != 0,
//               let currentRange = range,
//               currentRange.endMessageId == lastMessageId {
//                messagesFromRangePredicate = self.createRangePredicate(startMessageId: currentRange.startMessageId, endMessageId: nil)
//            } else {
//                messagesFromRangePredicate = self.createRangePredicate(startMessageId: range?.startMessageId, endMessageId: range?.endMessageId)
//            }
            let direction: LoadDirection = initialMessageId == lastMessageId ? .prev : .near
            // `initialMessageId` comes from the ChatChannel snapshot the screen was opened with,
            // which can already be behind the database — a message forwarded into this channel a
            // moment ago, for instance, is stored before the screen is pushed but is not in that
            // snapshot's `lastMessage`. Anchoring a bottom-opening window on it would end the
            // window at the stale id and leave the newer rows out of the first render, and nothing
            // in the open path fetches the tail again (the server page writes identical values, so
            // no change event follows, and `fetchPrevMessagesFromDB` only widens backwards). So
            // anchor at the true bottom of the local data instead, which is what `.prev` means
            // here. A `.near` open is deliberately positioned on the unread message, so it keeps
            // its own anchor and reaches the rest of the tail through scroll pagination.
            let anchorMessageId: MessageId = direction == .prev ? 0 : initialMessageId
            let fetchOffset = calculateMessageFetchOffset(
                predicate: messagesFromRangePredicate,
                messageId: anchorMessageId,
                fetchLimit: fetchLimit,
                direction: direction
            )

            self.startObserver(
                fetchOffset: fetchOffset,
                fetchLimit: fetchLimit,
                fetchPredicate: messagesFromRangePredicate,
                completion: completion
            )
        }
    }
    
    open func loadNear(
        at messageId: MessageId,
        done: ((NSPredicate?) -> Void)? = nil
    ) {
        logger.debug("[Message Observer] load near for channelId: \(channelId), at messageId: \(messageId)")
        guard isObserverStarted else {
            done?(nil)
            return
        }
        loadRangeProvider.fetchPreviousRange(
            channelId: channelId,
            lastMessageId: messageId
        ) { [weak self] range in
            guard let self else { return }
            if let range {
                let predicate = self.getMessagesFromRangePredicate(range: range)
                let offset = self.calculateFetchOffset(range: range, middleMessageId: messageId, fetchLimit: self.fetchLimit)
                self.loadNear(predicate: predicate, fetchOffset: offset) {
                    done?(predicate)
                }
            } else {
                done?(nil)
            }
        }
    }
    
    open func loadNear(
        predicate: NSPredicate? = nil,
        fetchOffset: Int = 0,
        fetchLimit: Int = 0,
        done: (() -> Void)? = nil
    ) {
        self.load(from: fetchOffset, limit: fetchLimit, predicate: predicate, done: done)
    }
    
    open func loadNext(
        after messageId: MessageId,
        predicate: NSPredicate? = nil,
        done: (() -> Void)? = nil
    ) {
        logger.debug("[Message Observer] load next for channelId: \(channelId), at messageId: \(messageId)")
        guard isObserverStarted else {
            done?()
            return
        }
        loadNext(done: done)
    }
    
    open func loadPrev(
        before messageId: MessageId,
        done: (() -> Void)? = nil
    ) {
        logger.debug("[Message Observer] load prev for channelId: \(channelId), at messageId: \(messageId)")
        guard isObserverStarted else {
            done?()
            return
        }
        loadPrev(done: done)
    }
    
    /// Re-anchors the window around `messageId`.
    ///
    /// `done(true)` means a restart is on its way — started now or queued behind the one
    /// in flight (see `LazyDatabaseObserver.restartObserver`); `done(false)` means none
    /// will happen: the observer is stopped, no range covers the message, or
    /// `shouldProceed` said no. `shouldProceed` is asked right before the restart, after
    /// the asynchronous range lookup: a caller whose intent may have been superseded in
    /// the meantime (a newer jump) answers `false` there instead of re-anchoring the list
    /// onto a target the user has already left behind.
    open func restartToNear(
        at messageId: MessageId,
        done: ((Bool) -> Void)? = nil,
        completion: (() -> Void)? = nil,
        shouldProceed: (() -> Bool)? = nil
    ) {
        // A restart in flight is not a reason to refuse: the request queues behind it.
        guard isObserverStarted || isObserverRestarting else {
            done?(false)
            return
        }
        loadRangeProvider
            .maxRange(
                channelId: channelId,
                triggeredMessageId: messageId
            ) { [weak self] range in
                guard let self, let range else {
                    done?(false)
                    return
                }
                if let shouldProceed, !shouldProceed() {
                    done?(false)
                    return
                }
                let predicate = self.getMessagesFromRangePredicate(range: range)
                let offset = self.calculateMessageFetchOffset(
                    predicate: predicate,
                    messageId: messageId,
                    direction: .near
                )
                self.restartObserver(
                    fetchPredicate: predicate,
                    offset: offset,
                    completion: completion
                )
                done?(true)
            }
    }
    
    open func calculateMessageFetchOffset(
        predicate: NSPredicate? = nil,
        messageId: MessageId = 0,
        fetchLimit: Int? = nil,
        direction: LoadDirection
    ) -> Int {
        var fetchOffset: Int
        if messageId == 0 {
            fetchOffset = totalCountOfItems(predicate: predicate) - (fetchLimit ?? self.fetchLimit)
        } else {
            let limit = fetchLimit ?? self.fetchLimit
            let fetchPredicate = predicate ?? self.fetchPredicate
            
            let beforePredicate = fetchPredicate
                .and(predicate: NSPredicate(format: "id <= %lld", messageId))
            
            let beforeCount = self.totalCountOfItems(predicate: beforePredicate)
            fetchOffset = beforeCount
            switch direction {
            case .next:
                let afterCount = totalCountOfItems(predicate: fetchPredicate) - fetchOffset
                if afterCount < limit {
                    fetchOffset -= limit - afterCount
                }
            case .prev:
                fetchOffset -= limit
            case .near:
                fetchOffset -= limit / 2
            }
        }
        return max(fetchOffset, 0)
    }
    
    open func updatePredicateForNextMessages(
        currentMessageId: MessageId,
        done: ((Bool) -> Void)? = nil
    ) {
        guard isObserverStarted else {
            done?(false)
            return
        }
        loadRangeProvider
            .maxRange(
                channelId: channelId,
                triggeredMessageId: currentMessageId
            ) { [weak self] range in
                guard let self, let range else {
                    done?(false)
                    return
                }
                loadRangeProvider
                    .fetchNextRange(
                        channelId: channelId,
                        lastMessageId: range.startMessageId
                    ) {[weak self] nextRange in
                        guard let self, let nextRange
                        else {
                            done?(false)
                            return
                        }
                        var endMessageId: MessageId? {
                            if nextRange.channelLastMessageId != 0,
                               nextRange.channelLastMessageId == nextRange.endMessageId {
                                return nil
                            }
                            return nextRange.endMessageId
                        }
                        let predicate = self.createRangePredicate(startMessageId: nextRange.startMessageId, endMessageId: endMessageId)
                        if range == nextRange,
                           self.fetchPredicate == predicate {
                            done?(true)
                            return
                        }
                        
                        let offset = calculateMessageFetchOffset(
                            predicate: predicate,
                            messageId: currentMessageId,
                            direction: .next) - fetchLimit
                        update(predicate: predicate, fetchOffset: offset)
                        done?(true)
                    }
            }
    }
    
    open func updatePredicateForPrevMessages(
        currentMessageId: MessageId,
        done: ((Bool) -> Void)? = nil
    ) {
        guard isObserverStarted else {
            done?(false)
            return
        }
        loadRangeProvider
            .maxRange(
                channelId: channelId,
                triggeredMessageId: currentMessageId
            ) { [weak self] range in
                guard let self, let range else {
                    done?(false)
                    return
                }
                loadRangeProvider
                    .fetchPreviousRange(
                        channelId: channelId,
                        lastMessageId: range.startMessageId
                    ) {[weak self] prevRange in
                        guard let self
                        else {
                            done?(false)
                            return
                        }
                        
                        let predicate: NSPredicate
                        if let prevRange {
                            var endMessageId: MessageId? {
                                if prevRange.channelLastMessageId != 0,
                                   prevRange.channelLastMessageId == prevRange.endMessageId {
                                    return nil
                                }
                                return prevRange.endMessageId
                            }
                            predicate = self.createRangePredicate(startMessageId: prevRange.startMessageId, endMessageId: endMessageId)
                        } else {
                            var endMessageId: MessageId? {
                                if range.channelLastMessageId != 0,
                                   range.channelLastMessageId == range.endMessageId {
                                    return nil
                                }
                                return range.endMessageId
                            }
                            predicate = self.createRangePredicate(startMessageId: nil, endMessageId: endMessageId)
                        }
                        let offset = calculateMessageFetchOffset(
                            predicate: predicate,
                            messageId: currentMessageId,
                            direction: .prev
                        )
                        update(predicate: predicate, fetchOffset: offset)
                        done?(true)
                    }
            }
    }
    
    open func resetRangePredicateIfNeeded(restartObserver: Bool = true) -> Bool {
        if fetchPredicate != defaultFetchPredicate {
            update(predicate: defaultFetchPredicate)
            if restartObserver {
                self.restartObserver(fetchPredicate: defaultFetchPredicate)
            }
            return true
        }
        return false
    }
    
    open func calculateMessageFetchOffset(
        messageId: MessageId = 0,
        fetchLimit: UInt = ChannelViewModel.messagesFetchLimit) -> Int {
            var fetchOffset: Int
            if messageId == 0 {
                // Counted on the whole list: callers restart on `defaultFetchPredicate`. Counted
                // inside the loaded window, the restart stopped short of the newest rows.
                fetchOffset = totalCountOfItems(predicate: defaultFetchPredicate) - Int(fetchLimit)
            } else {
                let beforePredicate = defaultFetchPredicate
                    .and(predicate: .init(format: "id < %lld", messageId))
                let beforeCount = totalCountOfItems(predicate: beforePredicate)
                fetchOffset = beforeCount
                let afterCount = totalCountOfItems(predicate: defaultFetchPredicate) - fetchOffset
                if  afterCount < fetchLimit {
                    fetchOffset -= Int(fetchLimit) - afterCount
                }
            }
            return max(fetchOffset, 0)
        }
}

fileprivate extension LazyMessagesObserver {
    
    func loadRanges(
        for lastMessageId: MessageId,
        completion: @escaping ([ChatLoadRange]) -> Void
    ) {
        if lastMessageId == 0 {
            loadRangeProvider.fetchLoadRanges(channelId: channelId) { ranges in
                completion(ranges)
            }
        } else {
            loadRangeProvider.fetchPreviousRange(
                channelId: channelId,
                lastMessageId: lastMessageId
            ) { range in
                if let range {
                    completion([range])
                } else {
                    completion([])
                }
            }
        }
    }
    
    func getMessagesFromRangePredicate(
        range: LoadRangeDTO?
    ) -> NSPredicate {
        guard let range else {
            return currentFetchPredicate
        }
        let startMessageId = range.startMessageId
        let endMessageId = range.endMessageId
        return defaultFetchPredicate
            .and(predicate: .init(format: "id >= %lld AND id <= %lld", startMessageId, endMessageId))
    }
    
    func getMessagesFromRangePredicate(
        range: ChatLoadRange?
    ) -> NSPredicate {
        guard let range else {
            return currentFetchPredicate
        }
        let startMessageId = range.startMessageId
        let endMessageId = range.endMessageId
        return defaultFetchPredicate
            .and(predicate: .init(format: "id >= %lld AND id <= %lld", startMessageId, endMessageId))
    }
    
    func createRangePredicate(
        startMessageId: MessageId?,
        endMessageId: MessageId?
    ) -> NSPredicate {
        var predicate = defaultFetchPredicate
        if let startMessageId {
            predicate = predicate.and(predicate: .init(format: "id >= %lld", startMessageId))
        }
        if let endMessageId {
            predicate = predicate.and(predicate: .init(format: "id <= %lld", endMessageId))
        }
        return predicate
    }
    
    func calculateFetchOffset(
        range: LoadRangeDTO?,
        middleMessageId: MessageId,
        fetchLimit: Int
    ) -> Int {
        guard let range else {
            return 0
        }
        let startMessageId = range.startMessageId
        let endMessageId = range.endMessageId
        let predicate = defaultFetchPredicate
            .and(predicate: .init(format: "id >= %lld AND id <= %lld", startMessageId, middleMessageId))
        let totalCount = self.totalCountOfItems(predicate: predicate) - fetchLimit / 2
        
        return totalCount > 0 ? totalCount : 0
    }
    
    func calculateFetchOffset(
        range: ChatLoadRange?,
        middleMessageId: MessageId,
        fetchLimit: Int
    ) -> Int {
        guard let range else {
            return 0
        }
        let startMessageId = range.startMessageId
        let endMessageId = range.endMessageId
        let predicate = defaultFetchPredicate
            .and(predicate: .init(format: "id >= %lld AND id <= %lld", startMessageId, middleMessageId))
        let totalCount = self.totalCountOfItems(predicate: predicate) - fetchLimit / 2
        
        return totalCount > 0 ? totalCount : 0
    }
    
    func calculateFetchOffset(
        range: LoadRangeDTO?,
        lowestMessageId: MessageId,
        fetchLimit: Int
    ) -> Int {
        guard let range else {
            return 0
        }
        let startMessageId = range.startMessageId
        let predicate = defaultFetchPredicate
            .and(predicate: .init(format: "id >= %lld AND id <= %lld", startMessageId, lowestMessageId))
        let totalCount = self.totalCountOfItems(predicate: predicate)
        
        return totalCount
    }
    
    func calculateFetchOffset(
        range: LoadRangeDTO?,
        highMessageId: MessageId,
        fetchLimit: Int
    ) -> Int {
        guard let range else {
            return 0
        }
        let startMessageId = range.startMessageId
        let endMessageId = range.endMessageId
        let predicate = defaultFetchPredicate
            .and(predicate: .init(format: "id >= %lld AND id <= %lld", startMessageId, highMessageId))
        let totalCount = self.totalCountOfItems(predicate: predicate) - fetchLimit
        
        return max(0, totalCount)
    }
}
