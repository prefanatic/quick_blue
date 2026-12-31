import Foundation
import XCTest
import quick_blue_darwin

final class RunnerTests: XCTestCase {
  func testDarwinPluginIsLinked() {
    let plugin: AnyClass = QuickBlueDarwinPlugin.self
    XCTAssertTrue(NSClassFromString(NSStringFromClass(plugin)) == QuickBlueDarwinPlugin.self)
  }
}
