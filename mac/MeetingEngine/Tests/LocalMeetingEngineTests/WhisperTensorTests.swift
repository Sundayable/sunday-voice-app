import CoreML
import WhisperKit
import XCTest

final class WhisperTensorTests: XCTestCase {
    func testHalfPrecisionCacheAndMask() throws {
        // Multiple pages, so a Float-width store cannot hide in row padding.
        let cache = try MLMultiArray(shape: [1, 512, 1, 224], dataType: .float16, initialValue: FloatType(0))
        XCTAssertEqual(cache[0].floatValue, 0)
        XCTAssertEqual(cache[cache.count - 1].floatValue, 0)
        let mask = try MLMultiArray(shape: [1, 224], dataType: .float16, initialValue: FloatType(-10000))
        mask[0] = 0
        XCTAssertEqual(mask[0].floatValue, 0)
        XCTAssertEqual(mask[1].floatValue, -10000)
        XCTAssertEqual(mask[223].floatValue, -10000)
    }

    func testDecoderCopiesOnlyTheSelectedHalfPrecisionColumn() throws {
        func tensor(_ width: Int) throws -> MLMultiArray {
            try MLMultiArray(shape: [1, 2, 1, NSNumber(value: width)], dataType: .float16, initialValue: FloatType(0))
        }
        let keys = try tensor(224), values = try tensor(224)
        let keySlice = try tensor(1), valueSlice = try tensor(1)
        keySlice[[0, 0, 0, 0]] = 1
        keySlice[[0, 1, 0, 0]] = 2
        valueSlice[[0, 0, 0, 0]] = 3
        valueSlice[[0, 1, 0, 0]] = 4
        TextDecoder.updateKVCache(keyTensor: keys, keySlice: keySlice, valueTensor: values,
                                  valueSlice: valueSlice, insertAtIndex: 1)
        XCTAssertEqual(keys[[0, 0, 0, 1]], 1)
        XCTAssertEqual(keys[[0, 1, 0, 1]], 2)
        XCTAssertEqual(values[[0, 0, 0, 1]], 3)
        XCTAssertEqual(values[[0, 1, 0, 1]], 4)
        XCTAssertEqual(values[[0, 0, 0, 2]], 0)
    }

    func testAlignmentCopyUsesHalfPrecisionRows() throws {
        let weights = try MLMultiArray(shape: [4, 1500], dataType: .float16, initialValue: FloatType(0))
        let slice = try MLMultiArray(shape: [1, 1500], dataType: .float16, initialValue: FloatType(0))
        slice[0] = 1
        slice[1499] = 2
        TextDecoder.updateAlignmentWeights(alignmentTensor: weights, alignmentSlice: slice, insertAtIndex: 0)
        XCTAssertEqual(weights[[1, 0]], 1)
        XCTAssertEqual(weights[[1, 1499]], 2)
        XCTAssertEqual(weights[[2, 0]], 0)
    }
}
