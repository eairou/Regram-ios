# MARK: Regram — one-tap channel repeat (copy-resend) engine and UI.
load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "RGChannelRepeatUI",
    module_name = "RGChannelRepeatUI",
    srcs = glob(["Sources/**/*.swift"]),
    copts = ["-warnings-as-errors"],
    deps = [
        "//Reza/RGLogging:RGLogging",
        "//Reza/RGSimpleSettings:RGSimpleSettings",
        "//Reza/RGStrings:RGStrings",
        "//submodules/AccountContext",
        "//submodules/AsyncDisplayKit",
        "//submodules/Display",
        "//submodules/LocalizedPeerData",
        "//submodules/Postbox",
        "//submodules/SSignalKit/SwiftSignalKit",
        "//submodules/TelegramCore",
        "//submodules/TelegramPresentationData",
    ],
    visibility = ["//visibility:public"],
)
