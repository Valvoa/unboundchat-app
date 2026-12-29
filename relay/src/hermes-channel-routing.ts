// SPDX-License-Identifier: MIT
export type HermesRootRoutingMode = "dm" | "group";

interface StoredHermesChannelRouting {
  channelId: string;
  parentChannelId: string | null;
  rootRoutingMode: HermesRootRoutingMode;
}

export interface HermesChannelSourceRoute {
  appChannelId: string;
  chatId: string;
  chatType: "dm" | "group" | "thread";
  threadId: string | null;
}

interface HermesRelaySessionRoute {
  kind: "dm" | "group" | "thread";
  chatId: string;
  threadId: string | null;
  ownerId: string | null;
}

/** Maps one stored app channel to the sole stock source used for that history. */
export function hermesChannelSourceRoute(
  channel: StoredHermesChannelRouting,
): HermesChannelSourceRoute {
  if (channel.parentChannelId !== null) {
    if (channel.rootRoutingMode !== "group") {
      throw new Error("invalid_channel_routing");
    }
    return {
      appChannelId: channel.channelId,
      chatId: channel.parentChannelId,
      chatType: "thread",
      threadId: channel.channelId,
    };
  }
  return {
    appChannelId: channel.channelId,
    chatId: channel.channelId,
    chatType: channel.rootRoutingMode,
    threadId: null,
  };
}

export function parseHermesRelaySessionRoute(
  value: unknown,
): HermesRelaySessionRoute | null {
  if (typeof value !== "string" || value.length > 500) return null;
  const thread = /^agent:[^:]+:relay:thread:([^:]+):([^:]+)$/.exec(value);
  if (thread !== null) {
    return {
      kind: "thread",
      chatId: thread[1]!,
      threadId: thread[2]!,
      ownerId: null,
    };
  }
  const root = /^agent:[^:]+:relay:(dm|group):([^:]+)(?::([^:]+))?$/.exec(
    value,
  );
  if (root === null || root[1] === "dm" && root[3] !== undefined) return null;
  return {
    kind: root[1] as "dm" | "group",
    chatId: root[2]!,
    threadId: null,
    ownerId: root[3] ?? null,
  };
}

/** Conversation identity is separate from the physical transport route. */
export function hermesConversationSourceRoute(
  conversation: {conversationId:string;rootChannelId:string;threadId:string|null;legacyChannelId:string|null},
  rootRoutingMode: HermesRootRoutingMode,
): HermesChannelSourceRoute {
  if (conversation.threadId === null) {
    if (conversation.legacyChannelId !== conversation.rootChannelId || conversation.conversationId !== conversation.rootChannelId) throw new Error("invalid_channel_routing");
    return {appChannelId:conversation.conversationId,chatId:conversation.rootChannelId,chatType:rootRoutingMode,threadId:null};
  }
  return {appChannelId:conversation.conversationId,chatId:conversation.rootChannelId,chatType:"thread",threadId:conversation.threadId};
}
