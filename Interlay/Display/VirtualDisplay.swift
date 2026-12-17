//
//  VirtualDisplay.swift
//  Interlay
//
//  Creates a virtual extended display on macOS using CoreGraphics' CGVirtualDisplaySPI
//  via runtime Objective-C bridging so no private framework linking is required.
//

import CoreGraphics
import Foundation

public struct VirtualDisplayConfig: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var refreshRate: Double
    public var hiDPI: Bool
    public var name: String

    public init(
        width: Int = 1920,
        height: Int = 1080,
        refreshRate: Double = 60.0,
        hiDPI: Bool = false,
        name: String = "Interlay Android Display"
    ) {
        self.width = width
        self.height = height
        self.refreshRate = refreshRate
        self.hiDPI = hiDPI
        self.name = name
    }

    public static let presets: [(label: String, width: Int, height: Int)] = [
        ("1280 × 800 (Tablet)", 1280, 800),
        ("1920 × 1080 (FHD)", 1920, 1080),
        ("2560 × 1440 (QHD)", 2560, 1440),
        ("2560 × 1600 (WQXGA)", 2560, 1600)
    ]
}

public final class VirtualDisplay: @unchecked Sendable {
    public let displayID: CGDirectDisplayID
    public let config: VirtualDisplayConfig
    private let displayObject: AnyObject

    public init?(config: VirtualDisplayConfig) {
        guard
            let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
            let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
            let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
            let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type
        else {
            InterlayLog("VirtualDisplay: CGVirtualDisplay SPI classes unavailable on this macOS version")
            return nil
        }

        let descriptor = descriptorClass.init()
        descriptor.setValue(DispatchQueue.main, forKey: "queue")
        descriptor.setValue(config.name, forKey: "name")
        var resolutions = VirtualDisplayConfig.presets.map { (width: $0.width, height: $0.height) }
        if !resolutions.contains(where: { $0.width == config.width && $0.height == config.height }) {
            resolutions.append((config.width, config.height))
        }
        let maxWidth = resolutions.map(\.width).max() ?? config.width
        let maxHeight = resolutions.map(\.height).max() ?? config.height
        descriptor.setValue(UInt32(maxWidth), forKey: "maxPixelsWide")
        descriptor.setValue(UInt32(maxHeight), forKey: "maxPixelsHigh")
        // Approximate 11-inch tablet physical size in mm
        descriptor.setValue(NSValue(size: NSSize(width: 240, height: 150)), forKey: "sizeInMillimeters")
        descriptor.setValue(UInt32(0x1234), forKey: "productID")
        descriptor.setValue(UInt32(0x4E52), forKey: "vendorID") // "NR"
        descriptor.setValue(UInt32(maxWidth * 10_000 + maxHeight), forKey: "serialNum")

        let initDisplay = NSSelectorFromString("initWithDescriptor:")
        typealias DisplayInitIMP = @convention(c) (AnyObject, Selector, AnyObject) -> Unmanaged<AnyObject>?
        guard let displayTarget = Self.allocate(displayClass),
              let displayInitIMP = class_getMethodImplementation(displayClass, initDisplay),
              let displayObj = unsafeBitCast(displayInitIMP, to: DisplayInitIMP.self)(
                displayTarget.takeUnretainedValue(), initDisplay, descriptor
              )?.takeRetainedValue() else { return nil }

        let initMode = NSSelectorFromString("initWithWidth:height:refreshRate:")
        typealias ModeInitIMP = @convention(c) (AnyObject, Selector, UInt, UInt, Double) -> Unmanaged<AnyObject>?
        guard let modeInitIMP = class_getMethodImplementation(modeClass, initMode) else { return nil }
        let initializeMode = unsafeBitCast(modeInitIMP, to: ModeInitIMP.self)
        var modes: [AnyObject] = []
        for resolution in resolutions {
            guard let modeTarget = Self.allocate(modeClass),
                  let mode = initializeMode(modeTarget.takeUnretainedValue(), initMode,
                      UInt(resolution.width / (config.hiDPI ? 2 : 1)),
                      UInt(resolution.height / (config.hiDPI ? 2 : 1)), config.refreshRate)?.takeRetainedValue()
            else { return nil }
            modes.append(mode)
        }
        let settings = settingsClass.init()
        settings.setValue(UInt32(config.hiDPI ? 1 : 0), forKey: "hiDPI")
        settings.setValue(modes, forKey: "modes")

        let applySelector = NSSelectorFromString("applySettings:")
        typealias ApplySettingsIMP = @convention(c) (AnyObject, Selector, AnyObject) -> ObjCBool
        guard let applyIMP = class_getMethodImplementation(displayClass, applySelector),
              unsafeBitCast(applyIMP, to: ApplySettingsIMP.self)(displayObj, applySelector, settings).boolValue
        else { return nil }

        guard let idNum = displayObj.value(forKey: "displayID") as? UInt32, idNum != 0 else {
            InterlayLog("VirtualDisplay: displayID is 0")
            return nil
        }

        self.displayID = idNum
        self.config = config
        self.displayObject = displayObj
        InterlayLog("VirtualDisplay: created displayID=\(idNum) (\(config.width)x\(config.height)@\(Int(config.refreshRate))Hz)")
    }

    func activateConfiguredMode() async throws -> Bool {
        try await activateMode(config)
    }

    func activateMode(_ config: VirtualDisplayConfig) async throws -> Bool {
        func matches(_ mode: CGDisplayMode) -> Bool {
            mode.pixelWidth == config.width && mode.pixelHeight == config.height &&
                (mode.width != mode.pixelWidth) == config.hiDPI &&
                abs(mode.refreshRate - config.refreshRate) < 1
        }

        // WindowServer can initially select a smaller mode. The requested
        // resolution may become available or take effect on a later update.
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        var requested = false
        for attempt in 0..<10 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(150)) }
            if let active = CGDisplayCopyDisplayMode(displayID), matches(active) { return true }
            if !requested,
               let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
               let selected = modes.first(where: matches) {
                requested = CGDisplaySetDisplayMode(displayID, selected, nil) == .success
            }
        }
        return false
    }

    private static func allocate(_ type: NSObject.Type) -> Unmanaged<AnyObject>? {
        let selector = NSSelectorFromString("alloc")
        guard let metaclass = object_getClass(type),
              let implementation = class_getMethodImplementation(metaclass, selector) else { return nil }
        typealias AllocIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        return unsafeBitCast(implementation, to: AllocIMP.self)(type, selector)
    }

    deinit {
        InterlayLog("VirtualDisplay: tearing down displayID=\(displayID)")
    }
}
