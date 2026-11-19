#!/usr/bin/env python3
"""Deterministic, dependency-free Xcode project generator for this standalone app."""
from pathlib import Path
import hashlib, plistlib, shutil, os
root = Path(__file__).resolve().parent.parent
# Keep v2 sidecars in a dedicated resource directory; v1 names stay unchanged.
v2_resources = root/'FanLab/Resources/body-bat-v2'
v2_resources.mkdir(parents=True, exist_ok=True)
for name in ['scaler', 'schema', 'metadata']:
    shutil.copyfile(root/f'Vendor/hitting-body-bat-ios-v2/{name}.json', v2_resources/f'{name}.json')
objects = {}
def uid(name): return hashlib.sha1(name.encode()).hexdigest()[:24].upper()
def obj(name, value):
    ident=uid(name); objects[ident]=value; return ident
def q(s): return '"'+str(s).replace('\\','\\\\').replace('"','\\"')+'"'
def array(values): return '('+','.join(values)+',)' if values else '()'
def dictionary(values): return '{'+''.join(f'{k}={q(v)};' for k,v in values.items())+'}'
products=[]; groups=[]; targets=[]
for name,folder,producttype,extension in [('FanLab','FanLab','com.apple.product-type.application','app'),('FanLabTests','FanLabTests','com.apple.product-type.bundle.unit-test','xctest'),('FanLabUITests','FanLabUITests','com.apple.product-type.bundle.ui-testing','xctest')]:
    refs=[]; builds=[]; resources=[]
    for path in sorted((root/folder).glob('*.swift')):
        ref=obj(str(path.relative_to(root)), '{isa=PBXFileReference;lastKnownFileType=sourcecode.swift;path='+q(path.name)+';sourceTree="<group>";}')
        refs.append(ref)
        builds.append(obj('build'+str(path.relative_to(root)),'{isa=PBXBuildFile;fileRef='+ref+';}'))
    files = []
    if name=='FanLab':
        files = [('Vendor/kinatrax-display-v1/KinaTraxDisplay.json','text.json',False), ('Vendor/kinatrax-display-v1/KinaTraxDisplay.bin','file',False), ('Vendor/bat-tracking-v1/BatEndpoint.mlpackage','folder.mlpackage',True), ('Vendor/bat-tracking-v1/bat-export.json','text.json',False), ('Vendor/bat-tracking-v1/BAT-LICENSE.txt','text',False), ('Vendor/hitting-motion-ios-v1/HittingMotion.mlpackage','folder.mlpackage',True)] + [(f'Vendor/hitting-motion-ios-v1/{n}.json','text.json',False) for n in ['scaler','schema','metadata','example-input']]
        files += [('Vendor/hitting-body-bat-ios-v2/HittingBatMotion.mlpackage','folder.mlpackage',True), ('FanLab/Resources/body-bat-v2','folder',False)]
    elif name=='FanLabTests':
        files = [(f'Vendor/hitting-motion-ios-v1/{n}.json','text.json',False) for n in ['example-left','example-long','example-expected','swift-left-output']] + [('FanLabTests/Fixtures/bone-alignment-reference.json','text.json',False), ('FanLabTests/Fixtures/kinatrax-display-reference.json','text.json',False), ('FanLabTests/Fixtures/model-preparation-reference.json','text.json',False), ('FanLabTests/Fixtures/bat-native-reference.json','text.json',False), ('FanLabTests/Fixtures/bat-parity-square.png','image.png',False), ('FanLabTests/Fixtures/bat-parity-source.png','image.png',False), ('FanLabTests/Fixtures/recorded-replay-bframes.mov','video.quicktime',False)]
    if name=='FanLabTests': files += [('FanLabTests/Fixtures/body-bat-v2-fixtures','folder',False)]
    # Private integration fixtures are optional; never create dangling build references.
    if name == 'FanLabTests':
        files = [item for item in files if (root / item[0]).exists()]
    for resource,kind,source in files:
        ref=obj(name+resource,'{isa=PBXFileReference;lastKnownFileType='+kind+';path='+q('../'+resource)+';sourceTree="<group>";}')
        refs.append(ref)
        build=obj('build'+name+resource,'{isa=PBXBuildFile;fileRef='+ref+';}')
        (builds if source else resources).append(build)
    if name=='FanLab':
        refs.append(obj('assets','{isa=PBXFileReference;lastKnownFileType=folder.assetcatalog;path=Assets.xcassets;sourceTree="<group>";}'))
        refs.append(obj('Info.plist','{isa=PBXFileReference;lastKnownFileType=text.plist.xml;path=Info.plist;sourceTree="<group>";}'))
    groups.append(obj(folder+'group','{isa=PBXGroup;children='+array(refs)+';path='+q(folder)+';sourceTree="<group>";}'))
    product=obj(name+'product','{isa=PBXFileReference;explicitFileType='+q('wrapper.application' if extension=='app' else 'wrapper.cfbundle')+';includeInIndex=0;path='+q(name+'.'+extension)+';sourceTree=BUILT_PRODUCTS_DIR;}')
    products.append(product)
    phases=[obj(name+'sources','{isa=PBXSourcesBuildPhase;buildActionMask=2147483647;files='+array(builds)+';runOnlyForDeploymentPostprocessing=0;}'),obj(name+'frameworks','{isa=PBXFrameworksBuildPhase;buildActionMask=2147483647;files=();runOnlyForDeploymentPostprocessing=0;}')]
    if name=='FanLab':
        assetbuild=obj('assetbuild','{isa=PBXBuildFile;fileRef='+uid('assets')+';}')
        resources.append(assetbuild)
    if resources:
        phases.append(obj(name+'resources','{isa=PBXResourcesBuildPhase;buildActionMask=2147483647;files='+array(resources)+';runOnlyForDeploymentPostprocessing=0;}'))
    configs=[]
    for configuration in ['Debug','Release']:
        settings={'PRODUCT_NAME':'$(TARGET_NAME)','PRODUCT_BUNDLE_IDENTIFIER':os.environ.get('FANLAB_BUNDLE_IDENTIFIER', 'com.example.fanlab')+('' if name=='FanLab' else '.'+name.lower()),'SDKROOT':'iphoneos','SUPPORTED_PLATFORMS':'iphoneos iphonesimulator','IPHONEOS_DEPLOYMENT_TARGET':'18.0','TARGETED_DEVICE_FAMILY':'1','SWIFT_VERSION':'5.0','CODE_SIGN_STYLE':'Automatic','DEVELOPMENT_TEAM':os.environ.get('FANLAB_DEVELOPMENT_TEAM', ''),'SWIFT_OPTIMIZATION_LEVEL':'-Onone' if configuration=='Debug' else '-O','DEBUG_INFORMATION_FORMAT':'dwarf' if configuration=='Debug' else 'dwarf-with-dsym','ENABLE_TESTABILITY':'YES' if configuration=='Debug' else 'NO','SWIFT_ACTIVE_COMPILATION_CONDITIONS':'DEBUG' if configuration=='Debug' else '', 'LD_RUNPATH_SEARCH_PATHS':'$(inherited) @executable_path/Frameworks @loader_path/Frameworks','GENERATE_INFOPLIST_FILE':'NO' if name=='FanLab' else 'YES'}
        if name=='FanLab': settings.update(INFOPLIST_FILE='FanLab/Info.plist',ASSETCATALOG_COMPILER_APPICON_NAME='AppIcon',CURRENT_PROJECT_VERSION='7',MARKETING_VERSION='0.5',SUPPORTS_MACCATALYST='NO',ENABLE_USER_SCRIPT_SANDBOXING='YES')
        elif name=='FanLabTests': settings.update(TEST_HOST='$(BUILT_PRODUCTS_DIR)/FanLab.app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/FanLab',BUNDLE_LOADER='$(TEST_HOST)')
        else: settings['TEST_TARGET_NAME']='FanLab'
        configs.append(obj(name+configuration,'{isa=XCBuildConfiguration;buildSettings='+dictionary(settings)+';name='+configuration+';}'))
    configlist=obj(name+'configs','{isa=XCConfigurationList;buildConfigurations='+array(configs)+';defaultConfigurationIsVisible=0;defaultConfigurationName=Release;}')
    deps=[]
    if name!='FanLab':
        proxy=obj(name+'proxy','{isa=PBXContainerItemProxy;containerPortal='+uid('project')+';proxyType=1;remoteGlobalIDString='+uid('FanLabtarget')+';remoteInfo=FanLab;}')
        deps=[obj(name+'dependency','{isa=PBXTargetDependency;target='+uid('FanLabtarget')+';targetProxy='+proxy+';}')]
    targets.append(obj(name+'target','{isa=PBXNativeTarget;buildConfigurationList='+configlist+';buildPhases='+array(phases)+';buildRules=();dependencies='+array(deps)+';name='+name+';productName='+name+';productReference='+product+';productType='+q(producttype)+';}'))
productsGroup=obj('Products','{isa=PBXGroup;children='+array(products)+';name=Products;sourceTree="<group>";}')
mainGroup=obj('main','{isa=PBXGroup;children='+array(groups+[productsGroup])+';sourceTree="<group>";}')
projectconfigs=[]
for config in ['Debug','Release']:
    projectconfigs.append(obj('project'+config,'{isa=XCBuildConfiguration;buildSettings={CLANG_ENABLE_MODULES=YES;CLANG_ENABLE_OBJC_ARC=YES;};name='+config+';}'))
pc=obj('projectconfigs','{isa=XCConfigurationList;buildConfigurations='+array(projectconfigs)+';defaultConfigurationIsVisible=0;defaultConfigurationName=Release;}')
project=obj('project','{isa=PBXProject;attributes={BuildIndependentTargetsInParallel=YES;LastUpgradeCheck=2600;};buildConfigurationList='+pc+';compatibilityVersion="Xcode 14.0";developmentRegion=en;hasScannedForEncodings=0;knownRegions=(en,Base);mainGroup='+mainGroup+';productRefGroup='+productsGroup+';projectDirPath="";projectRoot="";targets='+array(targets)+';}')
p=root/'FanLab.xcodeproj'; p.mkdir(exist_ok=True)
(p/'project.pbxproj').write_text('// !$*UTF8*$!\n{archiveVersion=1;classes={};objectVersion=56;objects={\n'+'\n'.join(k+'='+v+';' for k,v in sorted(objects.items()))+'\n};rootObject='+project+';}\n')
def buildref(name): return f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid(name+"target")}" BuildableName="{name}.{"app" if name=="FanLab" else "xctest"}" BlueprintName="{name}" ReferencedContainer="container:FanLab.xcodeproj"/>'
scheme=f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{buildref('FanLab')}</BuildActionEntry></BuildActionEntries></BuildAction>
<TestAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" shouldUseLaunchSchemeArgsEnv="YES"><Testables>{''.join('<TestableReference skipped="NO" parallelizable="NO">'+buildref(n)+'</TestableReference>' for n in ['FanLabTests','FanLabUITests'])}</Testables></TestAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{buildref('FanLab')}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{buildref('FanLab')}</BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>'''
(p/'xcshareddata/xcschemes').mkdir(parents=True,exist_ok=True)
(p/'xcshareddata/xcschemes/FanLab.xcscheme').write_text(scheme)
info={'CFBundleDevelopmentRegion':'en','CFBundleDisplayName':'Fan Lab','CFBundleExecutable':'$(EXECUTABLE_NAME)','CFBundleIdentifier':'$(PRODUCT_BUNDLE_IDENTIFIER)','CFBundleInfoDictionaryVersion':'6.0','CFBundleName':'$(PRODUCT_NAME)','CFBundlePackageType':'APPL','CFBundleShortVersionString':'$(MARKETING_VERSION)','CFBundleVersion':'$(CURRENT_PROJECT_VERSION)','LSRequiresIPhoneOS':True,'NSCameraUsageDescription':'Fan Lab records a two-second swing and finds body joints on this iPhone.','NSMotionUsageDescription':'Fan Lab uses phone orientation to keep the camera and replay upright.','UILaunchScreen':{},'UISupportedInterfaceOrientations':['UIInterfaceOrientationPortrait','UIInterfaceOrientationLandscapeLeft','UIInterfaceOrientationLandscapeRight'],'UIRequiredDeviceCapabilities':['arm64'],'UIFileSharingEnabled':True,'LSSupportsOpeningDocumentsInPlace':True,'UIApplicationSceneManifest':{'UIApplicationSupportsMultipleScenes':False}}
(root/'FanLab/Info.plist').write_bytes(plistlib.dumps(info))
print(p)
