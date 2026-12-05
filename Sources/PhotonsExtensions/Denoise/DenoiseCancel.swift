//
//  DenoiseCancel.swift
//
//  601 — the cooperative cancellation contract for a denoise that has already started.
//
//  Before 601 the background row was closed only after the engine returned, and the engine was
//  allowed to finish the item it was already working on. That made 取消 a request to stop *later*,
//  which is not what the panel's button says. A job now receives this closure on every long loop it
//  owns; it is read-only on the worker (`@Sendable` snapshot of the main-actor flag) and may be
//  checked as often as the engine can afford.
//
//  The error is deliberately its own type: `CatalogSession` must distinguish "the user stopped it"
//  from "the run failed", otherwise a cancelled job would surface a red failure notice and count a
//  failure on the row.
//

import Foundation

/// Thrown when a denoise observes a cancellation. No product may be written or imported after this.
public struct DenoiseCancelledError: Error, Sendable, Equatable, CustomStringConvertible {
    public init() {}
    public var description: String { "denoise cancelled" }
}
