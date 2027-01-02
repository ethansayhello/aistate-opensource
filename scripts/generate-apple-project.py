"""Generate the iPhone app, watch companion and their widget extension targets."""

import shutil
import hashlib
import json
import subprocess
import os
import plistlib
from pathlib import Path
import re
import xml.etree.ElementTree as ET

from project_config import relay_host, setting

root = Path(__file__).resolve().parent.parent
daily = os.environ.get("AISTATE_DAILY") == "1"
environment = os.environ.get("AISTATE_ENV", "test")
if environment not in ("test", "production"):
    raise SystemExit("AISTATE_ENV must be test or production")
host = "" if daily else relay_host()
debug_flags = "DEBUG"
if daily:
    debug_flags += " DAILY_QA"
elif environment == "test":
    debug_flags += " AISTATE_STAGING"
out = root / "target" / ("daily-apple" if daily else "apple")
project = out / "AIState.xcodeproj"
project.mkdir(parents=True, exist_ok=True)
prefix = os.environ.get("AISTATE_BUNDLE_PREFIX", "com.aistate")
if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", prefix):
    raise SystemExit("AISTATE_BUNDLE_PREFIX must be a reverse DNS bundle prefix")

phone = f"{prefix}.phone"
watch = f"{phone}.watchkitapp"
phone_group = f"group.{phone}"
watch_group = f"group.{watch}"
keychain_group = f"$(AppIdentifierPrefix){phone}.sync"
objects = {}


def uid(name):
    return hashlib.sha1(name.encode()).hexdigest()[:24].upper()


def add(kind, label, **attributes):
    key = uid(f"{kind}:{label}")
    objects[key] = dict(isa=kind, **attributes)
    return key


def write_plist(name, contents):
    (out / name).write_bytes(plistlib.dumps(contents))
    return f"$(SRCROOT)/{name}"


def configurations(name, settings):
    debug = add("XCBuildConfiguration", name + ".Debug", name="Debug", buildSettings={
        **settings, "SWIFT_OPTIMIZATION_LEVEL": "-Onone", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": debug_flags,
    })
    release = add("XCBuildConfiguration", name + ".Release", name="Release", buildSettings={
        "AISTATE_PUSH_ENVIRONMENT": "production",
        **settings, "SWIFT_OPTIMIZATION_LEVEL": "-O", "SWIFT_COMPILATION_MODE": "wholemodule",
    })
    return add("XCConfigurationList", name, buildConfigurations=[debug, release],
               defaultConfigurationIsVisible=0, defaultConfigurationName="Release")


def phase(kind, label, files, **settings):
    return add("PBX" + kind + "BuildPhase", label, files=files, buildActionMask=2147483647,
               runOnlyForDeploymentPostprocessing=0, **settings)


common = ["shared/Language.swift", "shared/SyncProtocol.swift", "shared/CompanionState.swift", "shared/CompanionStyle.swift"]
widget_common = common + ["shared/DigestWidget.swift"]
definitions = {
    "AIStatePhone": (phone, "iphone", False, common + ["shared/LanguagePicker.swift", "shared/FeedbackView.swift", "ios/PushInbox.swift", "shared/SimulatorWatchLink.swift", "ios/PhoneApp.swift", "ios/PhoneModel.swift"]),
    "AIStateNotifications": (phone + ".notifications", "iphone", True,
                             ["shared/Language.swift", "shared/SyncProtocol.swift", "shared/CompanionState.swift",
                              "ios/PushInbox.swift", "ios-notifications/NotificationService.swift"]),
    "AIStatePhoneWidgets": (phone + ".widgets", "iphone", True, widget_common + ["ios-widgets/PhoneWidgets.swift", "shared/ActivityCard.swift"]),
    "AIStateWatch": (watch, "watch", False, common + ["shared/LanguagePicker.swift", "shared/SimulatorWatchLink.swift", "watch/WatchApp.swift"]),
    "AIStateWatchWidgets": (watch + ".widgets", "watch", True, widget_common + ["watch-widgets/WatchWidgets.swift"]),
}

if daily:
    definitions["AIStatePhone"][3].append("ios-tests/SimulatorObserver.swift")

file_refs = {
    file: add("PBXFileReference", file, lastKnownFileType="sourcecode.swift", path="../../apps/" + file,
              sourceTree="SOURCE_ROOT")
    for files in sorted({tuple(definition[3]) for definition in definitions.values()})
    for file in files
}
# Generate both platforms' asset catalogs from the same artwork as the Mac app.
catalog = out / "Brand.xcassets"
icon = catalog / "AppIcon.appiconset"
mark = catalog / "Robot.imageset"
info = {"info": {"author": "xcode", "version": 1}}
for directory in (icon, mark):
    directory.mkdir(parents=True, exist_ok=True)
(catalog / "Contents.json").write_text(json.dumps(info))
(mark / "Contents.json").write_text(json.dumps({**info, "images": [
    {"idiom": "universal", "filename": "robot.png", "scale": "3x"},
    {"idiom": "universal", "filename": "robot2.png", "scale": "2x"}
]}))
(icon / "Contents.json").write_text(json.dumps({**info, "images": [
    {"idiom": "universal", "platform": platform, "size": "1024x1024", "filename": "icon.png"}
    for platform in ("ios", "watchos")
]}))
subprocess.run(["xcrun", "swift", str(root / "scripts/apple-icons.swift"),
                str(root / "assets/branding/aistate-logo-robot.png"), str(icon / "icon.png"),
                str(mark / "robot.png"), str(mark / "robot2.png")], check=True)
for tool in ("Codex", "WorkBuddy", "CodeBuddy"):
    images = catalog / (tool + ".imageset")
    images.mkdir(exist_ok=True)
    shutil.copyfile(root / "assets/activity" / (tool + ".png"), images / "icon.png")
    subprocess.run(["sips", "-Z", "94", str(images / "icon.png"), "--out", str(images / "icon2.png")],
                   stdout=subprocess.DEVNULL, check=True)
    (images / "Contents.json").write_text(json.dumps({**info, "images": [
        {"idiom": "universal", "filename": "icon.png", "scale": "3x"},
        {"idiom": "universal", "filename": "icon2.png", "scale": "2x"}
    ]}))
file_refs["robot"] = add("PBXFileReference", "robot", lastKnownFileType="folder.assetcatalog",
                         path=catalog.name, sourceTree="SOURCE_ROOT")
localized_info = []
for locale, description in [("en", "Scan the AIState pairing QR code on your Mac."), ("zh-Hans", "扫描电脑上的 AIState 配对二维码。")]:
    folder = out / (locale + ".lproj")
    folder.mkdir(exist_ok=True)
    strings = folder / "InfoPlist.strings"
    strings.write_text(f'"NSCameraUsageDescription" = "{description}";\n')
    localized_info.append(add("PBXFileReference", locale, name=locale, lastKnownFileType="text.plist.strings",
                              path=str(strings.relative_to(out)), sourceTree="SOURCE_ROOT"))
file_refs["infoStrings"] = add("PBXVariantGroup", "localizedInfo", name="InfoPlist.strings",
                               children=localized_info, sourceTree="<group>")
# CompanionState uses the shared app group and falls back to standard defaults.
write_plist("PrivacyInfo.xcprivacy", {"NSPrivacyAccessedAPITypes": [{
    "NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults",
    "NSPrivacyAccessedAPITypeReasons": ["CA92.1", "1C8F.1"],
}]})
file_refs["privacy"] = add("PBXFileReference", "privacy", lastKnownFileType="text.xml",
                           path="PrivacyInfo.xcprivacy", sourceTree="SOURCE_ROOT")
products = {}
for name, (_, _, widget, _) in definitions.items():
    extension = "appex" if widget else "app"
    products[name] = add("PBXFileReference", name, explicitFileType="wrapper.app-extension" if widget else "wrapper.application",
                         includeInIndex=0, path=f"{name}.{extension}", sourceTree="BUILT_PRODUCTS_DIR")

project_id = uid("PBXProject:AIState")
target_ids = {}
for name, (bundle, platform, widget, files) in definitions.items():
    ios = platform == "iphone"
    group = phone_group if ios else watch_group
    property_list = {
        "AIStateRelayHost": host,
        "CFBundleDevelopmentRegion": "$(DEVELOPMENT_LANGUAGE)",
        "CFBundleDisplayName": "AIState",
        "CFBundleExecutable": "$(EXECUTABLE_NAME)",
        "CFBundleIdentifier": "$(PRODUCT_BUNDLE_IDENTIFIER)",
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "$(PRODUCT_NAME)",
        "CFBundlePackageType": "XPC!" if widget else "APPL",
        "CFBundleShortVersionString": "1.0.1",
        "CFBundleVersion": "8",
        "AIStateAppGroup": group,
        "CFBundleLocalizations": ["zh-Hans", "en"],
    }
    entitlements = {"com.apple.security.application-groups": [group]}
    if ios:
        entitlements["keychain-access-groups"] = [keychain_group]
        property_list["AIStateKeychainGroup"] = keychain_group
    if name == "AIStateNotifications":
        property_list["NSExtension"] = {
            "NSExtensionPointIdentifier": "com.apple.usernotifications.service",
            "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).NotificationService",
        }
    elif widget:
        property_list["NSExtension"] = {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}
    elif ios:
        download_host = "" if daily else setting("AISTATE_DOWNLOAD_HOST")
        if download_host:
            property_list["AIStateDownloadHost"] = download_host
        entitlements["aps-environment"] = os.environ.get("AISTATE_APNS_ENV", "development")
        entitlements["com.apple.developer.usernotifications.time-sensitive"] = True
        property_list.update({
            "AIStatePushEnvironment": "$(AISTATE_PUSH_ENVIRONMENT)",
            "NSCameraUsageDescription": "扫描电脑上的 AIState 配对二维码。",
            "NSSupportsLiveActivities": True,
            "UIBackgroundModes": ["remote-notification"],
            "UIApplicationSupportsIndirectInputEvents": True,
            "UILaunchScreen": {},
            "UISupportedInterfaceOrientations~ipad": [
                "UIInterfaceOrientationPortrait", "UIInterfaceOrientationPortraitUpsideDown",
                "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight",
            ],
            "CFBundleURLTypes": [{"CFBundleURLName": phone, "CFBundleURLSchemes": ["aistate"]}],
        })
    else:
        property_list.update({"WKApplication": True, "WKCompanionAppBundleIdentifier": phone,
                              "CFBundleURLTypes": [{"CFBundleURLName": bundle, "CFBundleURLSchemes": ["aistate"]}]})
    sdk = "iphoneos" if ios else "watchos"
    settings = {
        "PRODUCT_NAME": name,
        "PRODUCT_BUNDLE_IDENTIFIER": bundle,
        "INFOPLIST_FILE": write_plist(name + ".plist", property_list),
        "CODE_SIGN_ENTITLEMENTS": write_plist(name + ".entitlements", entitlements),
        "CODE_SIGN_STYLE": "Automatic",
        "DEVELOPMENT_TEAM": "" if daily else setting("AISTATE_APPLE_TEAM"),
        "SDKROOT": sdk,
        "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator" if ios else "watchos watchsimulator",
        "TARGETED_DEVICE_FAMILY": "1,2" if ios else "4",
        "IPHONEOS_DEPLOYMENT_TARGET" if ios else "WATCHOS_DEPLOYMENT_TARGET": "18.0" if ios else "11.0",
        "SWIFT_VERSION": "5.0",
        "SKIP_INSTALL": "YES" if widget or not ios else "NO",
        "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks", "@executable_path/../../Frameworks"],
    }
    if widget:
        settings["APPLICATION_EXTENSION_API_ONLY"] = "YES"
    else:
        settings["ASSETCATALOG_COMPILER_APPICON_NAME"] = "AppIcon"
    sources = phase("Sources", name, [add("PBXBuildFile", f"{name}.{file}", fileRef=file_refs[file]) for file in files])
    logo = add("PBXBuildFile", name + ".robot", fileRef=file_refs["robot"])
    privacy = add("PBXBuildFile", name + ".privacy", fileRef=file_refs["privacy"])
    resources = [logo, privacy]
    if name == "AIStatePhone":
        resources.append(add("PBXBuildFile", name + ".infoStrings", fileRef=file_refs["infoStrings"]))
    phases = [sources, phase("Frameworks", name, []), phase("Resources", name, resources)]
    dependencies = []
    children = {
        "AIStatePhone": [("AIStateNotifications", 13, ""), ("AIStatePhoneWidgets", 13, ""), ("AIStateWatch", 16, "$(CONTENTS_FOLDER_PATH)/Watch")],
        "AIStateWatch": [("AIStateWatchWidgets", 13, "")],
    }.get(name, [])
    for child, destination, path in children:
        target = uid("PBXNativeTarget:" + child)
        proxy = add("PBXContainerItemProxy", name + child, containerPortal=project_id, proxyType=1,
                    remoteGlobalIDString=target, remoteInfo=child)
        dependencies.append(add("PBXTargetDependency", name + child, target=target, targetProxy=proxy))
        build_file = add("PBXBuildFile", name + child, fileRef=products[child], settings={"ATTRIBUTES": ["RemoveHeadersOnCopy"]})
        phases.append(phase("CopyFiles", name + child, [build_file], name="Embed " + child,
                            dstPath=path, dstSubfolderSpec=destination))
    target_ids[name] = add("PBXNativeTarget", name, name=name, productName=name, productReference=products[name],
                           buildConfigurationList=configurations(name, settings), buildPhases=phases,
                           buildRules=[], dependencies=dependencies,
                           productType="com.apple.product-type.app-extension" if widget else "com.apple.product-type.application")

test_name = "AIStatePhoneUITests"
test_source = "ios-tests/PhoneSmokeTests.swift"
file_refs[test_source] = add("PBXFileReference", test_source, lastKnownFileType="sourcecode.swift",
                             path="../../apps/" + test_source, sourceTree="SOURCE_ROOT")
products[test_name] = add("PBXFileReference", test_name, explicitFileType="wrapper.cfbundle",
                          includeInIndex=0, path=test_name + ".xctest", sourceTree="BUILT_PRODUCTS_DIR")
proxy = add("PBXContainerItemProxy", test_name, containerPortal=project_id, proxyType=1,
            remoteGlobalIDString=target_ids["AIStatePhone"], remoteInfo="AIStatePhone")
dependency = add("PBXTargetDependency", test_name, target=target_ids["AIStatePhone"], targetProxy=proxy)
outbox_source = "macos/SyncOutbox.swift"
file_refs[outbox_source] = add("PBXFileReference", outbox_source, lastKnownFileType="sourcecode.swift",
                               path="../../apps/" + outbox_source, sourceTree="SOURCE_ROOT")
test_build_files = [add("PBXBuildFile", test_name + file, fileRef=file_refs[file])
                    for file in [test_source, "shared/Language.swift", "shared/SyncProtocol.swift", outbox_source]]
test_configs = configurations(test_name, {
    "PRODUCT_NAME": test_name,
    "PRODUCT_BUNDLE_IDENTIFIER": phone + ".uitests",
    "GENERATE_INFOPLIST_FILE": "YES",
    "TEST_TARGET_NAME": "AIStatePhone",
    "SDKROOT": "iphoneos",
    "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
    "IPHONEOS_DEPLOYMENT_TARGET": "18.0",
    "TARGETED_DEVICE_FAMILY": "1,2",
    "SWIFT_VERSION": "5.0",
})
target_ids[test_name] = add("PBXNativeTarget", test_name, name=test_name, productName=test_name,
                            productReference=products[test_name], buildConfigurationList=test_configs,
                            buildPhases=[phase("Sources", test_name, test_build_files)], buildRules=[],
                            dependencies=[dependency], productType="com.apple.product-type.bundle.ui-testing")

product_group = add("PBXGroup", "Products", name="Products", children=list(products.values()), sourceTree="<group>")
main_group = add("PBXGroup", "Main", children=list(file_refs.values()) + [product_group], sourceTree="<group>")
add("PBXProject", "AIState", compatibilityVersion="Xcode 15.0", attributes={
    "LastUpgradeCheck": "1600",
    "TargetAttributes": {target_ids[test_name]: {"TestTargetID": target_ids["AIStatePhone"]}},
},
    buildConfigurationList=configurations("Project", {"CLANG_ENABLE_MODULES": "YES"}),
    developmentRegion="en", hasScannedForEncodings=0, knownRegions=["en", "zh-Hans", "Base"], mainGroup=main_group,
    productRefGroup=product_group, projectDirPath="", projectRoot="", targets=list(target_ids.values()))
(project / "project.pbxproj").write_bytes(plistlib.dumps({
    "archiveVersion": "1", "classes": {}, "objectVersion": "60", "objects": objects, "rootObject": project_id,
}))

schemes = project / "xcshareddata" / "xcschemes"
schemes.mkdir(parents=True, exist_ok=True)
for name in ("AIStatePhone", "AIStateWatch"):
    scheme = ET.Element("Scheme", LastUpgradeVersion="1600", version="1.7")
    build = ET.SubElement(scheme, "BuildAction", parallelizeBuildables="YES", buildImplicitDependencies="YES")
    entries = ET.SubElement(build, "BuildActionEntries")
    entry = ET.SubElement(entries, "BuildActionEntry", **{
        "buildFor" + action: "YES" for action in ("Testing", "Running", "Profiling", "Archiving", "Analyzing")
    })
    reference = {
        "BuildableIdentifier": "primary", "BlueprintIdentifier": target_ids[name], "BuildableName": name + ".app",
        "BlueprintName": name, "ReferencedContainer": "container:AIState.xcodeproj"
    }
    ET.SubElement(entry, "BuildableReference", **reference)
    if name == "AIStatePhone":
        test = ET.SubElement(scheme, "TestAction", buildConfiguration="Debug",
                             selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB",
                             selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB",
                             shouldUseLaunchSchemeArgsEnv="YES")
        testables = ET.SubElement(test, "Testables")
        testable = ET.SubElement(testables, "TestableReference", skipped="NO", parallelizable="NO")
        ET.SubElement(testable, "BuildableReference", BuildableIdentifier="primary",
                      BlueprintIdentifier=target_ids[test_name], BuildableName=test_name + ".xctest",
                      BlueprintName=test_name, ReferencedContainer="container:AIState.xcodeproj")
    launch = ET.SubElement(scheme, "LaunchAction", buildConfiguration="Debug",
                           selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB",
                           selectedLauncherIdentifier="Xcode.DebuggerFoundation.Launcher.LLDB", launchStyle="0")
    runnable = ET.SubElement(launch, "BuildableProductRunnable", runnableDebuggingMode="0")
    ET.SubElement(runnable, "BuildableReference", **reference)
    ET.SubElement(scheme, "ArchiveAction", buildConfiguration="Release", revealArchiveInOrganizer="YES")
    ET.ElementTree(scheme).write(schemes / f"{name}.xcscheme", encoding="utf-8", xml_declaration=True)
print(project)
