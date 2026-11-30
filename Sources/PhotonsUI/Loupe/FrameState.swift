import Foundation
import PhotonsCore

/// 573-C — 一帧的真相：**屏幕上那一帧**的像素、它是谁、它是怎么被做出来的。
///
/// 这是整个放大器唯一的一份「当前帧」快照（`LoupeController.frameState` 读它，`FrameSnapshotBox` 用锁保护它）。
/// 12 个字段每一个都对应过一次真实事故，注释原样保留——它们是这份契约的一部分，不是可删的旧文档。
extension LoupeController {
    struct FrameSnapshot {
        /// The rung the last presented frame came from — what `framing()` measures and what an edit
        /// frame reuses. `nil` before the first development of a photo lands.
        var image: LinearImage?
        /// 202 ④ — **whose pixels `image` holds** (`makeFrame`'s base identity).
        ///
        /// A photo switch does not clear the resident buffer: it stays until the next photo's first
        /// frame replaces it. `framing()` used to read it unconditionally, so between the switch and
        /// that frame the projection was built from the *previous* photo's pixel grid while the crop
        /// draft and `cropSourceSize` were the new photo's — the frame came out as a small patch in the
        /// corner (「刚好是 1/4 面积的左上角」) until the frame job caught up. A buffer is only usable
        /// for the photo it is a buffer of.
        var identity: String?
        /// 派单 105: which file `image` came from, so the automatic black level can ask the decoder for
        /// a second, measurement-only development of the same pixels' source. Stored with `image`.
        var url: URL?
        var scale: Double = 0.5
        var capabilities: DecoderCapabilities?

        // ── 340 · the graph group: the other half of the same frame ──────────────────────────────
        //
        // The `RenderGraph` this frame was rendered through. A **class** reference: one `graph?.x` on
        // the main thread is a retain, and until 340 the render queue could swap it and let go of the
        // last reference in the same instant — the main thread then retained freed memory and the next
        // release was the `.ips`. Copying the struct under the lock is that retain, on the right side
        // of the lock.
        var graph: RenderGraph?
        // 440 — **渲染本文档的 graph，不表示它拥有任何纹理。** 438 把它当成「拥有 `canvasTexture`
        // 的 graph」用过：缓存命中时这个字段还是上一张照片的 graph，于是缓存自己的副本被还进了
        // 渲染池。所有权只看 `FrameResult.owner` / `OwnedCanvasTexture.owner`。
        /// Which rung of which photo the graph was built for (`"<rung identity>-s<scale>"`). Read by
        /// `makeFrame` to decide whether the graph can be reused, and by `measureHistogramNow` to decide
        /// whether it can measure through it.
        var graphIdentity: String?
        /// 065: the **photo** `graph` was built from (`contentHash|assetID`, or a frame source's identity).
        ///
        /// The graph is the frame path's, and it is only replaced when a frame of the new photo is
        /// rendered — so between a photo switch and that first frame it still holds the previous
        /// picture's decoded pixels. The backdrop renders through this graph, which meant a request that
        /// outlived its photo could render **A's pixels through B's edit** and file the result under B's
        /// key: a backdrop that claims to be the new photo and is the old one. `renderBackdrop` compares
        /// this with the key.
        var graphPhoto: String?
        /// The decoder version / detail amounts `graph`'s buffer was developed with. The backdrop key
        /// carries them too (`DecodeInputs.key`), so a request that lands between a decoder switch and
        /// the new frame must not render the old buffer under the new key. White balance is deliberately
        /// not compared: the drag preview is an S1 gain on the resident buffer, not a new development.
        var graphDecodeVersion: String?
        var graphDetail: DetailSettings = .identity
    }
}
