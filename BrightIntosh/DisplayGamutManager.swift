//
//  DisplayGamutManager.swift
//  BrightIntosh
//

import Cocoa
@preconcurrency import ColorSync
import CoreGraphics
import OSLog

/// Expands color-managed SDR content toward the display's native gamut.
///
/// ColorSync normally preserves the colorimetry of sRGB content on a P3 display, so an
/// sRGB red is intentionally rendered inside the panel's red primary. The profile made
/// here keeps the display's factory calibration and tone curves, but moves its declared
/// colorants toward sRGB by the requested transform amount. Consequently, ColorSync
/// extends sRGB values toward the native panel range. Equal RGB values and the transfer
/// function are unchanged.
@MainActor
final class DisplayGamutManager {
    private struct AppliedDisplay {
        let uuid: CFUUID
        let profileID: AnyHashable
        let originalCustomProfileURL: URL?
        let generatedProfileURL: URL
        let strength: Float
    }

    private struct Matrix3 {
        var values: [Double]

        subscript(row: Int, column: Int) -> Double {
            get { values[row * 3 + column] }
            set { values[row * 3 + column] = newValue }
        }

        static func + (lhs: Matrix3, rhs: Matrix3) -> Matrix3 {
            Matrix3(values: zip(lhs.values, rhs.values).map(+))
        }

        static func * (lhs: Matrix3, rhs: Double) -> Matrix3 {
            Matrix3(values: lhs.values.map { $0 * rhs })
        }

        static func * (lhs: Matrix3, rhs: Matrix3) -> Matrix3 {
            var result = Matrix3(values: .init(repeating: 0, count: 9))
            for row in 0..<3 {
                for column in 0..<3 {
                    result[row, column] = (0..<3).reduce(0) {
                        $0 + lhs[row, $1] * rhs[$1, column]
                    }
                }
            }
            return result
        }

        func inverted() throws -> Matrix3 {
            let a = self[0, 0], b = self[0, 1], c = self[0, 2]
            let d = self[1, 0], e = self[1, 1], f = self[1, 2]
            let g = self[2, 0], h = self[2, 1], i = self[2, 2]
            let determinant =
                a * (e * i - f * h) -
                b * (d * i - f * g) +
                c * (d * h - e * g)
            guard abs(determinant) > 1e-12 else {
                throw CocoaError(.validationMissingMandatoryProperty)
            }
            return Matrix3(values: [
                (e * i - f * h) / determinant,
                (c * h - b * i) / determinant,
                (b * f - c * e) / determinant,
                (f * g - d * i) / determinant,
                (a * i - c * g) / determinant,
                (c * d - a * f) / determinant,
                (d * h - e * g) / determinant,
                (b * g - a * h) / determinant,
                (a * e - b * d) / determinant,
            ])
        }
    }

    private static let logger = Logger(
        subsystem: "Display Gamut",
        category: "ColorSync"
    )
    private static let recoveryDefaultsKey = "displayGamutRecoveryProfiles"
    private static let profileFolderName = "Gamut Profiles"
    private static let colorantTags = ["rXYZ", "gXYZ", "bXYZ"]

    private var appliedDisplays: [CGDirectDisplayID: AppliedDisplay] = [:]

    var isEnabled: Bool {
        !appliedDisplays.isEmpty
    }

    /// Restore profiles left active if the app was terminated before normal cleanup.
    static func restoreInterruptedSessionIfNeeded() {
        guard let recoveryProfiles = BrightIntoshSettings.defaults.dictionary(
            forKey: recoveryDefaultsKey
        ) as? [String: String] else {
            return
        }

        var profilesStillNeedingRecovery: [String: String] = [:]
        for (uuidString, originalURLString) in recoveryProfiles {
            guard let uuid = CFUUIDCreateFromString(nil, uuidString as CFString),
                  let deviceInfo = copyDeviceInfo(uuid: uuid),
                  let profileID = defaultProfileID(from: deviceInfo) else {
                profilesStillNeedingRecovery[uuidString] = originalURLString
                continue
            }

            let originalURL = originalURLString.isEmpty
                ? nil
                : URL(string: originalURLString)
            if !setCustomProfile(
                originalURL,
                uuid: uuid,
                profileID: profileID
            ) {
                profilesStillNeedingRecovery[uuidString] = originalURLString
            }
        }

        if profilesStillNeedingRecovery.isEmpty {
            BrightIntoshSettings.defaults.removeObject(forKey: recoveryDefaultsKey)
        } else {
            BrightIntoshSettings.defaults.set(
                profilesStillNeedingRecovery,
                forKey: recoveryDefaultsKey
            )
        }
    }

    func enable(screens: [NSScreen], strength: Float) {
        let clampedStrength = min(max(strength, 0), 1)
        if appliedDisplays.values.contains(where: {
            abs($0.strength - clampedStrength) > 0.001
        }) {
            disable()
        }

        let activeDisplayIDs = Set(screens.compactMap(\.displayId))
        for displayID in appliedDisplays.keys where !activeDisplayIDs.contains(displayID) {
            restore(displayID: displayID)
        }

        for screen in screens {
            guard let displayID = screen.displayId,
                  appliedDisplays[displayID] == nil else {
                continue
            }
            apply(displayID: displayID, strength: clampedStrength)
        }
    }

    func disable() {
        for displayID in Array(appliedDisplays.keys) {
            restore(displayID: displayID)
        }
    }

    private func apply(displayID: CGDirectDisplayID, strength: Float) {
        let uuid = CGDisplayCreateUUIDFromDisplayID(displayID).takeRetainedValue()
        guard let deviceInfo = Self.copyDeviceInfo(uuid: uuid),
              let profileID = Self.defaultProfileID(from: deviceInfo),
              let factoryProfileURL = Self.factoryProfileURL(
                from: deviceInfo,
                profileID: profileID
              ) else {
            Self.logger.error("Could not find the factory profile for display \(displayID)")
            return
        }

        let originalURL = Self.customProfileURL(
            from: deviceInfo,
            profileID: profileID
        )

        do {
            let generatedURL = try makeExpandedProfile(
                factoryProfileURL: factoryProfileURL,
                displayID: displayID,
                strength: strength
            )
            let applied = AppliedDisplay(
                uuid: uuid,
                profileID: profileID,
                originalCustomProfileURL: originalURL,
                generatedProfileURL: generatedURL,
                strength: strength
            )
            // Record recovery before changing persistent ColorSync state.
            appliedDisplays[displayID] = applied
            persistRecoveryState()
            guard Self.setCustomProfile(
                generatedURL,
                uuid: uuid,
                profileID: profileID
            ) else {
                appliedDisplays.removeValue(forKey: displayID)
                persistRecoveryState()
                try? FileManager.default.removeItem(at: generatedURL)
                Self.logger.error("ColorSync rejected the gamut profile for display \(displayID)")
                return
            }

            BrightnessDiagnosticHistory.record(
                "Enabled native gamut expansion for display \(displayID)"
            )
        } catch {
            Self.logger.error(
                "Could not create the gamut profile for display \(displayID): \(error.localizedDescription)"
            )
            BrightnessDiagnosticHistory.record(
                "Native gamut expansion failed for display \(displayID): \(error.localizedDescription)"
            )
        }
    }

    private func restore(displayID: CGDirectDisplayID) {
        guard let applied = appliedDisplays[displayID] else {
            return
        }

        let restored = Self.setCustomProfile(
            applied.originalCustomProfileURL,
            uuid: applied.uuid,
            profileID: applied.profileID
        )
        if restored {
            appliedDisplays.removeValue(forKey: displayID)
            try? FileManager.default.removeItem(at: applied.generatedProfileURL)
            BrightnessDiagnosticHistory.record(
                "Restored the original color profile for display \(displayID)"
            )
        } else {
            Self.logger.error("Could not restore the original profile for display \(displayID)")
        }
        persistRecoveryState()
    }

    private func makeExpandedProfile(
        factoryProfileURL: URL,
        displayID: CGDirectDisplayID,
        strength: Float
    ) throws -> URL {
        var profileError: Unmanaged<CFError>?
        guard let factoryProfile = ColorSyncProfileCreateWithURL(
            factoryProfileURL as CFURL,
            &profileError
        )?.takeRetainedValue() else {
            throw profileError?.takeRetainedValue() ??
                CocoaError(.fileReadCorruptFile)
        }
        guard let sRGBProfile = ColorSyncProfileCreateWithName(
            kColorSyncSRGBProfile?.takeUnretainedValue()
        )?.takeRetainedValue(),
              let expandedProfile = ColorSyncProfileCreateMutableCopy(
                factoryProfile
              )?.takeRetainedValue() else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let nativeTags = try Self.colorantTags.map {
            try xyzTag(profile: factoryProfile, signature: $0)
        }
        let sRGBTags = try Self.colorantTags.map {
            try xyzTag(profile: sRGBProfile, signature: $0)
        }
        let nativeMatrix = try Self.matrix(from: nativeTags)
        let sRGBMatrix = try Self.matrix(from: sRGBTags)

        // We want the physical output to be a linear blend between normal
        // colorimetric sRGB and the panel-native result. Solving the ColorSync
        // transform N * D^-1 * S for the declared profile matrix D gives:
        // D = S * inverse((1-t)S + tN) * N.
        let amount = Double(strength)
        let physicalTarget =
            (sRGBMatrix * (1 - amount)) + (nativeMatrix * amount)
        let declaredMatrix =
            try sRGBMatrix * physicalTarget.inverted() * nativeMatrix

        for (column, signature) in Self.colorantTags.enumerated() {
            let tag = try Self.replacingXYZ(
                in: nativeTags[column],
                with: (
                    declaredMatrix[0, column],
                    declaredMatrix[1, column],
                    declaredMatrix[2, column]
                )
            )
            ColorSyncProfileSetTag(
                expandedProfile,
                signature as CFString,
                tag as CFData
            )
        }

        profileError = nil
        let profileData = ColorSyncProfileCopyData(
            expandedProfile,
            &profileError
        ).takeRetainedValue() as Data
        if let error = profileError?.takeRetainedValue() {
            throw error
        }

        let folder = try profileFolder()
        let url = folder.appendingPathComponent(
            "BrightIntosh-\(displayID)-\(UUID().uuidString).icc"
        )
        try profileData.write(to: url, options: .atomic)
        return url
    }

    private func xyzTag(
        profile: ColorSyncProfile,
        signature: String
    ) throws -> Data {
        guard let tag = ColorSyncProfileCopyTag(
            profile,
            signature as CFString
        )?.takeRetainedValue() else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return tag as Data
    }

    private static func matrix(from tags: [Data]) throws -> Matrix3 {
        guard tags.count == 3 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let columns = try tags.map(xyz(from:))
        return Matrix3(values: [
            columns[0].0, columns[1].0, columns[2].0,
            columns[0].1, columns[1].1, columns[2].1,
            columns[0].2, columns[1].2, columns[2].2,
        ])
    }

    private static func xyz(from data: Data) throws -> (Double, Double, Double) {
        let bytes = [UInt8](data)
        guard bytes.count >= 20 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (
            fixedPoint(from: bytes, offset: 8),
            fixedPoint(from: bytes, offset: 12),
            fixedPoint(from: bytes, offset: 16)
        )
    }

    private static func replacingXYZ(
        in data: Data,
        with xyz: (Double, Double, Double)
    ) throws -> Data {
        var bytes = [UInt8](data)
        guard bytes.count >= 20 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        writeFixedPoint(xyz.0, to: &bytes, offset: 8)
        writeFixedPoint(xyz.1, to: &bytes, offset: 12)
        writeFixedPoint(xyz.2, to: &bytes, offset: 16)
        return Data(bytes)
    }

    private static func fixedPoint(
        from bytes: [UInt8],
        offset: Int
    ) -> Double {
        let bits =
            UInt32(bytes[offset]) << 24 |
            UInt32(bytes[offset + 1]) << 16 |
            UInt32(bytes[offset + 2]) << 8 |
            UInt32(bytes[offset + 3])
        return Double(Int32(bitPattern: bits)) / 65_536
    }

    private static func writeFixedPoint(
        _ value: Double,
        to bytes: inout [UInt8],
        offset: Int
    ) {
        let scaled = min(
            max((value * 65_536).rounded(), Double(Int32.min)),
            Double(Int32.max)
        )
        let bits = UInt32(bitPattern: Int32(scaled))
        bytes[offset] = UInt8((bits >> 24) & 0xff)
        bytes[offset + 1] = UInt8((bits >> 16) & 0xff)
        bytes[offset + 2] = UInt8((bits >> 8) & 0xff)
        bytes[offset + 3] = UInt8(bits & 0xff)
    }

    private func profileFolder() throws -> URL {
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let bundleFolder = applicationSupport.appendingPathComponent(
            Bundle.main.bundleIdentifier ?? "BrightIntosh",
            isDirectory: true
        )
        let folder = bundleFolder.appendingPathComponent(
            Self.profileFolderName,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        return folder
    }

    private func persistRecoveryState() {
        let profiles = Dictionary(
            uniqueKeysWithValues: appliedDisplays.values.map { applied in
                let uuid = CFUUIDCreateString(nil, applied.uuid) as String
                return (
                    uuid,
                    applied.originalCustomProfileURL?.absoluteString ?? ""
                )
            }
        )
        if profiles.isEmpty {
            BrightIntoshSettings.defaults.removeObject(
                forKey: Self.recoveryDefaultsKey
            )
        } else {
            BrightIntoshSettings.defaults.set(
                profiles,
                forKey: Self.recoveryDefaultsKey
            )
        }
    }

    private static func copyDeviceInfo(uuid: CFUUID) -> NSDictionary? {
        ColorSyncDeviceCopyDeviceInfo(
            kColorSyncDisplayDeviceClass.takeUnretainedValue(),
            uuid
        )?.takeRetainedValue() as NSDictionary?
    }

    private static func defaultProfileID(
        from deviceInfo: NSDictionary
    ) -> AnyHashable? {
        guard let factoryProfiles = deviceInfo[
            kColorSyncFactoryProfiles.takeUnretainedValue()
        ] as? NSDictionary else {
            return nil
        }
        return factoryProfiles[
            kColorSyncDeviceDefaultProfileID.takeUnretainedValue()
        ] as? AnyHashable
    }

    private static func factoryProfileURL(
        from deviceInfo: NSDictionary,
        profileID: AnyHashable
    ) -> URL? {
        guard let factoryProfiles = deviceInfo[
            kColorSyncFactoryProfiles.takeUnretainedValue()
        ] as? NSDictionary,
              let profileInfo = factoryProfiles[profileID] as? NSDictionary else {
            return nil
        }
        return profileInfo[
            kColorSyncDeviceProfileURL.takeUnretainedValue()
        ] as? URL
    }

    private static func customProfileURL(
        from deviceInfo: NSDictionary,
        profileID: AnyHashable
    ) -> URL? {
        guard let customProfiles = deviceInfo[
            kColorSyncCustomProfiles.takeUnretainedValue()
        ] as? NSDictionary else {
            return nil
        }
        return customProfiles[profileID] as? URL
    }

    private static func setCustomProfile(
        _ profileURL: URL?,
        uuid: CFUUID,
        profileID: AnyHashable
    ) -> Bool {
        let profileInfo: NSDictionary = [
            profileID: profileURL ?? NSNull(),
            kColorSyncProfileHostScope.takeUnretainedValue():
                kCFPreferencesCurrentHost,
            kColorSyncProfileUserScope.takeUnretainedValue():
                kCFPreferencesCurrentUser,
        ]
        return ColorSyncDeviceSetCustomProfiles(
            kColorSyncDisplayDeviceClass.takeUnretainedValue(),
            uuid,
            profileInfo
        )
    }
}
