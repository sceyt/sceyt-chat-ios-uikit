//
//  MessageDTO.swift
//  SceytChatUIKit
//
//  Created by Hovsep Keropyan on 29.09.22.
//  Copyright © 2022 Sceyt LLC. All rights reserved.
//

import Foundation
import CoreData
import SceytChat

@objc(MessageDTO)
public class MessageDTO: NSManagedObject {

    @NSManaged public var id: Int64
    @NSManaged public var tid: Int64
    @NSManaged public var channelId: Int64
    @NSManaged public var type: String
    @NSManaged public var state: Int16
    @NSManaged public var deliveryStatus: Int16
    @NSManaged public var transient: Bool
    @NSManaged public var silent: Bool
    @NSManaged public var incoming: Bool
    
    @NSManaged public var body: String
    @NSManaged public var metadata: String?
    
    @NSManaged public var createdAt: CDDate
    @NSManaged public var updatedAt: CDDate?
    @NSManaged public var autoDeleteAt: CDDate?
   
    @NSManaged public var repliedInThread: Bool
    @NSManaged public var replyCount: Int32
    @NSManaged public var displayCount: Int64
    @NSManaged public var disableMentionsCount: Bool
    @NSManaged public var replied: Bool
    @NSManaged public var unlisted: Bool
    @NSManaged public var viewOnce: Bool

    /// The pin state the server sends on this message. `nil` means never pinned.
    ///
    /// A projection kept here so the bubble's pin indicator repaints through the existing
    /// `LazyMessagesObserver` — which must list `pinDetails.isPinned` and
    /// `pinDetails.pinnedUntil` in its relationship key paths for that to happen.
    /// `PinnedMessageDTO` is the durable per-channel record; the two are always written in
    /// the same transaction (see `NSManagedObjectContext.pinMessage`).
    ///
    /// Not the same concept as `ChannelDTO.pinnedAt`, which means "channel pinned to the
    /// top of the channel list".
    @NSManaged public var pinDetails: PinDetailsDTO?

    @NSManaged public var markerTotal: [String: Int]?
    @NSManaged public var reactionTotal: Set<ReactionTotalDTO>?
    @NSManaged public var userMarkers: Set<MarkerDTO>?
    @NSManaged public var pendingMarkerNames: Set<String>?
    
    @NSManaged public var user: UserDTO?
    @NSManaged public var attachments: Set<AttachmentDTO>?
    @NSManaged public var userReactions: Set<ReactionDTO>?
    @NSManaged public var pendingReactions: Set<ReactionDTO>?
    
    @NSManaged public var reactions: Set<ReactionDTO>?
    
    @NSManaged public var orderedMentionedUserIds: [UserId]?
    @NSManaged public var mentionedUsers: Set<UserDTO>?
    
    @NSManaged public var linkMetadatas: Set<LinkMetadataDTO>?
    
    @NSManaged public var changedBy: UserDTO?
    @NSManaged public var lastMessageChannel: ChannelDTO?
    @NSManaged public var parent: MessageDTO?
    
    @NSManaged public var forwardMessageId: Int64
    @NSManaged public var forwardChannelId: Int64
    @NSManaged public var forwardHops: Int64
    @NSManaged public var forwardUser: UserDTO?
    
    @NSManaged public var bodyAttributes: Set<BodyAttributeDTO>?
    
    @NSManaged public var poll: PollDTO?
        
    public override func willSave() {
        super.willSave()
    }
    
    @nonobjc
    public static func fetchRequest() -> NSFetchRequest<MessageDTO> {
        return NSFetchRequest<MessageDTO>(entityName: entityName)
    }

    public static func fetch(id: MessageId, context: NSManagedObjectContext) -> MessageDTO? {
        let request = fetchRequest()
        request.sortDescriptor = NSSortDescriptor(keyPath: \MessageDTO.id, ascending: false)
        request.predicate = .init(format: "id == %lld", id)
        return fetch(request: request, context: context).first
    }

    public static func fetch(tid: Int64, channelId: Int64 = 0, context: NSManagedObjectContext) -> MessageDTO? {
        let request = fetchRequest()
        request.sortDescriptor = NSSortDescriptor(keyPath: \MessageDTO.tid, ascending: false)
        if channelId != 0 {
            request.predicate = .init(format: "tid == %lld AND channelId == %lld", tid, channelId)
        } else {
            request.predicate = .init(format: "tid == %lld", tid)
        }
        return fetch(request: request, context: context).first
    }
    
    public static func fetch(predicate: NSPredicate, context: NSManagedObjectContext) -> [MessageDTO] {
        let request = fetchRequest()
        request.sortDescriptor = NSSortDescriptor(keyPath: \MessageDTO.id, ascending: false)
        request.predicate = predicate
        return fetch(request: request, context: context)
    }

    public static func fetchOrCreate(id: MessageId, tid: Int64 = 0, channelId: Int64 = 0, context: NSManagedObjectContext) -> MessageDTO {
        let request = fetchRequest()
        request.sortDescriptor = NSSortDescriptor(keyPath: \MessageDTO.id, ascending: false)
        if id != 0 {
            request.predicate = NSPredicate(format: "id == %lld", id)
            if let dto = fetch(request: request, context: context).first {
                dto.id = Int64(id)
                return dto
            }
        }
        if tid != 0 {
            if channelId != 0 {
                request.predicate = NSPredicate(format: "tid == %lld AND channelId == %lld", tid, channelId)
            } else {
                request.predicate = NSPredicate(format: "tid == %lld", tid)
            }
            if let dto = fetch(request: request, context: context).first {
                dto.id = Int64(id)
                return dto
            }
        }

        let mo = insertNewObject(into: context)
        mo.id = Int64(id)
        return mo
    }

    /// How close to this device's clock a `createdAt` must be to count as stamped on this device
    /// (`Message.Builder` dates a message when it is built) rather than by the server.
    static let freshLocalStampWindow: TimeInterval = 60

    static func isFreshLocalStamp(_ date: Date, now: Date = Date()) -> Bool {
        abs(now.timeIntervalSince(date)) < freshLocalStampWindow
    }

    /// This outgoing message was just acked and moved from the phone's time `from` to the
    /// server's time `to`. The user's messages still unsent after it (pending or failed, written
    /// after it in the same list) keep the phone's time, so with the phone behind the server they
    /// would now sort above it, and a chat opened again shows 3, 4 pending above 1, 2 sent. They
    /// move just after it, in their order, never back; each takes the server's time on its own ack.
    /// The open chat list keeps its own order meanwhile (`LazyMessagesObserver.willPlaceAgain`).
    func carryUnsentFollowers(channelId: Int64, from: Date, to: Date, threadParentId: Int64?) {
        guard to > from, let context = managedObjectContext else { return }
        let request = MessageDTO.fetchRequest()
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSPredicate(format: "SELF != %@", self),
            NSPredicate(format: "channelId == %lld", channelId),
            NSPredicate(format: "incoming == false"),
            threadParentId.map { NSPredicate(format: "repliedInThread == true AND parent.id == %lld", $0) }
                ?? NSPredicate(format: "repliedInThread == false"),
            NSPredicate(format: "id == 0"),
            NSPredicate(format: "deliveryStatus IN %@", [
                MessageDeliveryStatus.pending.rawValue,
                MessageDeliveryStatus.failed.rawValue
            ].map { NSNumber(value: Int16($0)) }),
            NSPredicate(format: "createdAt > %@", from as NSDate)
        ])
        request.sortDescriptors = [.init(keyPath: \MessageDTO.createdAt, ascending: true)]
        guard let followers = try? context.fetch(request), !followers.isEmpty else { return }
        var previous = to
        for follower in followers {
            let next = max(follower.createdAt.bridgeDate, previous.addingTimeInterval(0.001))
            if next != follower.createdAt.bridgeDate {
                follower.createdAt = next.bridgeDate
            }
            previous = next
        }
    }

    public func map(_ map: Message) -> MessageDTO {
        // Read before `deliveryStatus` is updated below: still pending or failed means the server
        // has never confirmed this row, so this write is its ack.
        let isUnconfirmed = deliveryStatus == MessageDeliveryStatus.pending.rawValue
            || deliveryStatus == MessageDeliveryStatus.failed.rawValue
        // The row's own channel: the ack's `channelId` can be unset and is written over it below.
        let rowChannelId = channelId != 0 ? channelId : Int64(map.channelId)
        tid = (map.incoming || map.tid == 0) ? Int64(map.id) : Int64(map.tid)
        channelId = Int64(map.channelId)
        type = map.type
        state = Int16(map.state.rawValue)
        transient = map.transient
        silent = map.silent
        incoming = map.incoming
        body = map.body
        metadata = map.metadata
        let minValidCreatedAt = Date(timeIntervalSince1970: 60 * 60 * 24 * 2)
        if createdAt.bridgeDate < minValidCreatedAt {
            // A new row takes whatever the message carries.
            createdAt = map.createdAt.bridgeDate
        } else if map.id > 0,
                  map.createdAt >= minValidCreatedAt,
                  createdAt.bridgeDate != map.createdAt,
                  isUnconfirmed || !Self.isFreshLocalStamp(map.createdAt) {
            // A server-confirmed message carries the server's time, which is the truth. An outgoing
            // row was stored before the send with the phone's time; when the phone clock is off,
            // keeping it put the sent message above messages received just before it, for good.
            // - `id > 0` keeps unconfirmed writes (pending store, a resend) from overwriting; the
            //   date check keeps a payload without a real date from doing so.
            // - An unconfirmed row (pending/failed) takes the time: that write is the ack.
            // - A confirmed row already holds the server's time. It is corrected only by a date
            //   that is not a fresh local stamp: a `Message` rebuilt on this device
            //   (`ChatMessage.builder`) keeps the server id but is dated when it was built, and
            //   must not move the message. Rows stored with the phone's time before this fix are
            //   old, so the next server write of them still corrects them.
            let localCreatedAt = createdAt.bridgeDate
            createdAt = map.createdAt.bridgeDate
            if isUnconfirmed && !map.incoming {
                carryUnsentFollowers(
                    channelId: rowChannelId,
                    from: localCreatedAt,
                    to: map.createdAt,
                    threadParentId: map.repliedInThread ? Int64(map.parent?.id ?? 0) : nil
                )
            }
        }
        updatedAt = map.updatedAt?.bridgeDate
        autoDeleteAt = map.autoDeleteAt?.bridgeDate
        repliedInThread = map.repliedInThread
        replyCount = Int32(map.replyCount)
        displayCount = Int64(map.displayCount)
        disableMentionsCount = map.disableMentionsCount
        viewOnce = map.viewOnce
        if deliveryStatus == MessageDeliveryStatus.pending.rawValue {
            deliveryStatus = Int16(map.deliveryStatus.rawValue)
        } else if deliveryStatus == MessageDeliveryStatus.failed.rawValue,
                  map.deliveryStatus != .pending {
            deliveryStatus = Int16(map.deliveryStatus.rawValue)
        } else if deliveryStatus < map.deliveryStatus.rawValue {
            deliveryStatus = Int16(map.deliveryStatus.rawValue)
        }
        return self
    }

    public func convert() -> ChatMessage {
        .init(dto: self)
    }
}

extension MessageDTO {
    
    func map(_ map: NotificationPayload.Message) -> MessageDTO {
        body = map.body
        type = map.type
        metadata = map.metadata
        transient = map.transient
        incoming = true
        silent = false
        state = 0
        replyCount = 0
        repliedInThread = false
        displayCount = 1
        disableMentionsCount = false
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
       
        if let date = dateFormatter.date(from: map.createdAt) {
            createdAt = date.bridgeDate
        }
        
        if let date = dateFormatter.date(from: map.updatedAt),
            date.timeIntervalSince1970 > 1_000 {
            updatedAt = date.bridgeDate
        }
        
        switch map.deliveryStatus {
        case "read":
            deliveryStatus = Int16(MessageDeliveryStatus.displayed.rawValue)
        case "delivered":
            deliveryStatus = Int16(MessageDeliveryStatus.received.rawValue)
        default:
            deliveryStatus = Int16(MessageDeliveryStatus.sent.rawValue)
        }
        return self
    }
}

extension MessageDTO: Identifiable { }

extension MessageDTO {
    
    @objc
    public var daySectionIdentifier: Int {
        let calendar = Calendar.current
        var dateComponents = DateComponents()
        dateComponents.year = calendar.component(.year, from: createdAt.bridgeDate)
        dateComponents.month = calendar.component(.month, from: createdAt.bridgeDate)
        dateComponents.day = calendar.component(.day, from: createdAt.bridgeDate)
        dateComponents.hour = 0
        dateComponents.minute = 0
        if let date = calendar.date(from: dateComponents) {
            return Int(date.timeIntervalSince1970)
        }
        return 0
    }
}

public extension MessageDTO {

    static func lastMessage(predicate: NSPredicate, context: NSManagedObjectContext) -> MessageDTO? {
        // Add 1 minute buffer to match deleteExpiredAutoDeleteMessages threshold
        let threshold = Date().addingTimeInterval(-60).bridgeDate
        let autoDeletePredicate = NSPredicate(format: "autoDeleteAt == nil OR autoDeleteAt > %@", threshold)
        let combinedPredicate = NSCompoundPredicate(andPredicateWithSubpredicates: [predicate, autoDeletePredicate])

        // A sorted fetch, not a `max:` expression: with `.managedObjectIDResultType` Core Data
        // ignores `propertiesToFetch`, so that returned every matching row in no defined order
        // and `.last` was an arbitrary message (often the oldest). Same order as the list.
        let request = MessageDTO.fetchRequest()
        request.predicate = combinedPredicate
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \MessageDTO.createdAt, ascending: false),
            NSSortDescriptor(keyPath: \MessageDTO.id, ascending: false)
        ]
        request.fetchLimit = 1
        return (try? context.fetch(request))?.first
    }
}
