import Foundation

// The XPC interfaces between the app and the content-filter extension. Every argument is a
// `FilterWire` JSON message, so the two sides may run different builds; a message that does
// not decode is dropped on the receiving side. All calls are one-way (no reply blocks).

/// Implemented by the extension, called by the app.
@objc public protocol SubzeroFilterXPC {
    /// A `FilterSnapshot`. Also the heartbeat.
    func update(_ snapshot: Data)
    /// A `ProbeResult` for an earlier `ProbeRequest`.
    func probeResult(_ result: Data)
}

/// Implemented by the app, called by the extension.
@objc public protocol SubzeroFilterClientXPC {
    /// `[FilterFlowEvent]`.
    func flowEvents(_ events: Data)
    /// `[FilterHostEvent]`.
    func hostEvents(_ events: Data)
    /// A `ProbeRequest`.
    func probeRequest(_ request: Data)
}
