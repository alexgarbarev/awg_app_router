// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AWGAppRouter",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "AWGAppRouterKit"),
        // UI вынесен в библиотеку специально, чтобы геометрию окна можно было
        // проверять юнит-тестами (Tests/AWGAppRouterUITests) без Xcode-таргета;
        // исполняемый таргет — только shell приложения (AppDelegate)
        .target(name: "AWGAppRouterUI", dependencies: ["AWGAppRouterKit"]),
        .executableTarget(name: "AWGAppRouter", dependencies: ["AWGAppRouterUI"]),
        .executableTarget(name: "awgapprouterd", dependencies: ["AWGAppRouterKit"]),
        .testTarget(name: "AWGAppRouterKitTests", dependencies: ["AWGAppRouterKit"]),
        // F-2 (ревью PR #1): повтор неудачного снятия перехвата DNS — логика
        // демона; тесты идут через швы DNSRedirectKeeper, pfctl не трогается
        .testTarget(name: "awgapprouterdTests", dependencies: ["awgapprouterd"]),
        .testTarget(name: "AWGAppRouterUITests", dependencies: ["AWGAppRouterUI"],
                    exclude: ["Goldens"]),
    ]
)
