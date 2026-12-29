import Carbon.HIToolbox
import XCTest
@testable import DictationEngine

@MainActor
final class CarbonHotkeyTests: XCTestCase {
    func testSignatureFilterAcceptsOnlyDictationHotkeysAndNeverSwallowsTidy() {
        XCTAssertTrue(DictationEngine.shouldHandleHotKey(readStatus: noErr, signature: DictationEngine.hotkeySignature))
        XCTAssertFalse(DictationEngine.shouldHandleHotKey(readStatus: noErr, signature: 0x53_56_54_44)) // ClipboardTidy "SVTD"
        XCTAssertFalse(DictationEngine.shouldHandleHotKey(readStatus: OSStatus(eventNotHandledErr), signature: DictationEngine.hotkeySignature))
    }

    func testRegisterKeyHotkeysReportsFailedSystemCollisionsAndRegistersAvailableKeys() {
        let engine = DictationEngine()
        let cmdSpace = TriggerKind.key(keyCode: 49, modifiers: UInt32(cmdKey), mode: .bilingual)
        let f5 = TriggerKind.key(keyCode: 96, modifiers: 0, mode: .english)
        let fnHold = TriggerKind.modifierHold(keys: [.fn], mode: .bilingual, holdMilliseconds: 180)
        var attempted: [(UInt32, UInt32, OSType, UInt32)] = []

        engine.registerCarbonHotKey = { code, modifiers, id in
            attempted.append((code, modifiers, id.signature, id.id))
            if code == 49 && modifiers == UInt32(cmdKey) {
                return (OSStatus(eventHotKeyExistsErr), nil)
            }
            return (noErr, nil)
        }

        let failed = engine.registerKeyHotkeys([fnHold, cmdSpace, f5])
        XCTAssertEqual(failed, [cmdSpace])
        XCTAssertEqual(attempted.count, 2)
        XCTAssertEqual(attempted[0].0, 49)
        XCTAssertEqual(attempted[0].2, DictationEngine.hotkeySignature)
        XCTAssertEqual(attempted[1].0, 96)
        XCTAssertEqual(attempted[1].2, DictationEngine.hotkeySignature)
    }
}
