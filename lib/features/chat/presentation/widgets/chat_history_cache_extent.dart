// SPDX-License-Identifier: MIT
/// Build rich rows ahead of the viewport without retaining the whole chat.
///
/// The positioned-list implementation already has a two-viewport floor. Keep
/// that policy explicit in both transcripts; larger buffers increase retained
/// layout and image memory without removing the cost of mounting a rich row.
double chatHistoryCacheExtent(double viewportExtent) => viewportExtent * 2;
