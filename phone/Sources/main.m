#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <CommonCrypto/CommonDigest.h>
#import <dlfcn.h>
#import <sys/stat.h>
#import <unistd.h>
#import <fcntl.h>
#import <objc/message.h>
#import <stdint.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#import <limits.h>

extern BOOL HLRunPrivateGameExport(void(^)(NSString *),NSDictionary **,NSError **);
extern BOOL HLCreateGameCompilerIPA(NSString *,NSURL *,NSURL *,void(^)(NSString *),NSDictionary **,NSError **);
extern BOOL HLCreateHollowKnightCompilerIPA(NSURL *,NSURL *,void(^)(NSString *),NSDictionary **,NSError **);
extern BOOL HLFinishHollowKnightGameIPA(NSURL *,NSURL *,void(^)(NSString *),NSDictionary **,NSError **);
extern BOOL HLBuildHollowKnightDataArchive(NSURL *,NSURL *,void(^)(NSUInteger,NSUInteger,unsigned long long),NSDictionary **,NSError **);
extern NSData *HLConvertMacMachO(NSData *,NSDictionary *,NSDictionary *,NSError **);
extern BOOL HLExportCoreIPAWithRuntime(NSString *,NSString *,NSString *,NSError **);
extern BOOL HLExportCoreIPA(NSString *,NSString *,NSError **);
extern BOOL HLExportFixtureIPA(NSString *,NSString *,NSError **);

static NSString *HLDocuments(void) { return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,NSUserDomainMask,YES).firstObject; }
static BOOL HLIsLiveContainer(void) { return [NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent.lastPathComponent isEqual:@"Applications"]; }
static NSString *HLHash(NSURL *url, NSError **error) {
 NSInputStream *stream=[NSInputStream inputStreamWithURL:url];[stream open];CC_SHA256_CTX context;CC_SHA256_Init(&context);uint8_t buffer[65536];NSInteger count;
 while((count=[stream read:buffer maxLength:sizeof(buffer)])>0) CC_SHA256_Update(&context,buffer,(CC_LONG)count);
 NSError *failure=stream.streamError;[stream close];if(count<0||failure){if(error)*error=failure?:[NSError errorWithDomain:@"Loader" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Could not read a selected file."}];return nil;}
 unsigned char digest[CC_SHA256_DIGEST_LENGTH];CC_SHA256_Final(digest,&context);NSMutableString *s=[NSMutableString new];for(int i=0;i<CC_SHA256_DIGEST_LENGTH;i++)[s appendFormat:@"%02x",digest[i]];return s;
}
static id HLJSON(NSURL *url) { NSData *d=[NSData dataWithContentsOfURL:url];return d?[NSJSONSerialization JSONObjectWithData:d options:0 error:nil]:nil; }
static NSString *HLExportsDirectory(void){NSString *apps=NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent;NSString *base=[apps.lastPathComponent isEqual:@"Applications"]?apps.stringByDeletingLastPathComponent:HLDocuments();NSString *folder=[base stringByAppendingPathComponent:@"Hollow Builder Exports"];[NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];return folder;}
static NSURL *HLNextExport(NSString *name){NSString *folder=HLExportsDirectory(),*path=[folder stringByAppendingPathComponent:name];NSUInteger suffix=2;while([NSFileManager.defaultManager fileExistsAtPath:path])path=[folder stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%lu.%@",name.stringByDeletingPathExtension,(unsigned long)suffix++,name.pathExtension]];return [NSURL fileURLWithPath:path];}
static NSDictionary *HLCompilerAdaptation(void){NSString *game=NSBundle.mainBundle.infoDictionary[@"HLGameProfile"]?:@"hollow-knight";return HLJSON([NSBundle.mainBundle URLForResource:@"compiler-adaptations" withExtension:@"json" subdirectory:@"Profiles"])[game];}
static NSData *HLHexBytes(NSString *text){NSMutableData *data=[NSMutableData new];for(NSUInteger i=0;i+1<text.length;i+=2){unsigned int value=0;[[NSScanner scannerWithString:[text substringWithRange:NSMakeRange(i,2)]] scanHexInt:&value];uint8_t byte=value;[data appendBytes:&byte length:1];}return data;}
static BOOL HLAdaptSilksongCore(NSString *path,NSError **error){
 if(![NSBundle.mainBundle.infoDictionary[@"HLGameProfile"] isEqual:@"silksong"])return YES;
 NSDictionary *guard=HLJSON([NSBundle.mainBundle URLForResource:@"type-bridge-guard" withExtension:@"json" subdirectory:@"Profiles"]);NSString *text=[NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:error];NSRange start=[text rangeOfString:guard[@"method"]?:@"System_RuntimeType_IsAssignableFrom_System_Type:"];if(start.location==NSNotFound)return NO;NSUInteger body=start.location+start.length;NSRange end=[text rangeOfString:@"\nLme_" options:0 range:NSMakeRange(body,text.length-body)];if(end.location==NSNotFound)return NO;
 NSString *bridge=[NSString stringWithContentsOfFile:[NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"BuilderSupport/SilksongTypeBridge.s"] encoding:NSUTF8StringEncoding error:error];if(!bridge)return NO;
 NSString *replacement=@"\nstp x29, x30, [sp, #-0x30]!\nmov x29, sp\nstp x23, x24, [x29, #0x10]\nstp x25, x26, [x29, #0x20]\nbl _SilksongTypeAssignable\nldp x23, x24, [x29, #0x10]\nldp x25, x26, [x29, #0x20]\nldp x29, x30, [sp], #0x30\nret\n";
 NSMutableString *adapted=[text mutableCopy];[adapted replaceCharactersInRange:NSMakeRange(body,end.location-body) withString:replacement];[adapted appendFormat:@"\n%@\n",bridge];return [adapted writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:error];
}
static void HLWriteReport(NSDictionary *report) { NSData *d=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];[d writeToFile:[HLDocuments() stringByAppendingPathComponent:@"Loader-report.json"] atomically:YES]; }
static NSURL *HLFindGame(NSURL *root) {
 NSFileManager *fm=NSFileManager.defaultManager;
 if([fm fileExistsAtPath:[[root URLByAppendingPathComponent:@"Contents/Info.plist"] path]])return root;
 NSMutableArray<NSURL *> *queue=[NSMutableArray arrayWithObject:root];NSUInteger visited=0;
 while(queue.count&&visited++<256){NSURL *dir=queue.firstObject;[queue removeObjectAtIndex:0];NSArray *children=[fm contentsOfDirectoryAtURL:dir includingPropertiesForKeys:@[NSURLIsDirectoryKey,NSURLIsSymbolicLinkKey] options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
  for(NSURL *child in children){NSNumber *isDir,*symlink;[child getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];[child getResourceValue:&symlink forKey:NSURLIsSymbolicLinkKey error:nil];if(!isDir.boolValue||symlink.boolValue)continue;
   if([fm fileExistsAtPath:[[child URLByAppendingPathComponent:@"Contents/Info.plist"] path]])return child;
   if(child.pathComponents.count-root.pathComponents.count<4)[queue addObject:child];
  }
 }
 return nil;
}

@interface HLController : UIViewController <UIDocumentPickerDelegate>
@property UILabel *status;
@property UITextView *details;
@property UIButton *choose,*probe,*share;
@property BOOL busy,probeRan;
@property NSMutableDictionary *report;
@property NSString *selectedGame;
@end
@implementation HLController
- (void)viewDidLoad {
 [super viewDidLoad];fprintf(stderr,"HL loader view loaded\n");self.view.backgroundColor=[UIColor colorWithRed:.05 green:.08 blue:.13 alpha:1];self.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;self.selectedGame=self.selectedGame?:NSBundle.mainBundle.infoDictionary[@"HLGameProfile"]?:@"hollow-knight";self.title=[self.selectedGame isEqual:@"silksong"]?@"Silksong Builder":@"Hollow Knight Builder";
 self.report=[@{@"prototype":@1,@"trollstore_mode":@(!HLIsLiveContainer()),@"jit_requested":@NO} mutableCopy];
 UIStackView *stack=[UIStackView new];stack.axis=UILayoutConstraintAxisVertical;stack.spacing=18;stack.translatesAutoresizingMaskIntoConstraints=NO;[self.view addSubview:stack];
 UILabel *title=[UILabel new];title.text=@"Your files. On your phone.";title.font=[UIFont preferredFontForTextStyle:UIFontTextStyleTitle1];title.numberOfLines=0;[stack addArrangedSubview:title];
 UILabel *intro=[UILabel new];intro.numberOfLines=0;intro.font=[UIFont preferredFontForTextStyle:UIFontTextStyleBody];intro.text=@"Select the complete GOG Mac game folder for Hollow Knight or Silksong (any 1.0.x+ version).";[stack addArrangedSubview:intro];
 self.choose=[self button:@"Choose original game folder" action:@selector(chooseFolder)];[stack addArrangedSubview:self.choose];
 self.probe=[self button:@"Resume / Run on-device compiler" action:@selector(runProbe)];BOOL private=[NSBundle.mainBundle.infoDictionary[@"HLPrivateCompilerProbe"] boolValue];self.probe.enabled=private;[stack addArrangedSubview:self.probe];
 self.status=[UILabel new];self.status.numberOfLines=0;self.status.font=[UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];self.status.text=private?@"Compiler stage ready (supports automatic resume if interrupted).":@"Ready.";[stack addArrangedSubview:self.status];
 self.details=[UITextView new];self.details.editable=NO;self.details.font=[UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];self.details.backgroundColor=UIColor.secondarySystemBackgroundColor;[stack addArrangedSubview:self.details];[self.details.heightAnchor constraintGreaterThanOrEqualToConstant:130].active=YES;
 self.share=[self button:@"Share package / report" action:@selector(shareReport)];[stack addArrangedSubview:self.share];
 UILayoutGuide *safe=self.view.safeAreaLayoutGuide;[NSLayoutConstraint activateConstraints:@[[stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],[stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],[stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:20],[stack.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-20]]];
 BOOL isCompilerStage=[NSBundle.mainBundle.infoDictionary[@"HLCompilerStage"] boolValue];
 if(isCompilerStage){intro.text=@"Keep this app open while your game code is AOT-compiled (already built DLLs are automatically skipped on resume). When ready, choose the same original game folder to export your game package.";self.probe.hidden=YES;NSDictionary *saved=HLJSON([NSURL fileURLWithPath:[HLDocuments() stringByAppendingPathComponent:@"CompilerBuild.json"]]);if([saved[@"compiler_code_ready"] boolValue]){self.report=[saved mutableCopy];self.probeRan=YES;self.status.text=@"Native game code is ready. Choose the original game folder to export the game package.";}}
 else if([NSBundle.mainBundle.infoDictionary[@"HLBuilderSupportAvailable"] boolValue]){intro.text=HLIsLiveContainer()?@"1. Choose your GOG Mac game folder.\n2. Import the compiler IPA in LiveContainer (JIT disabled).\n3. Choose the same folder there to export your playable game IPA.":@"1. Choose your GOG Mac game folder.\n2. Install the exported CompilerStage .tipa in TrollStore and open it.\n3. Once AOT compilation finishes, choose the same folder there to export your playable Silksong .tipa.";self.probe.hidden=YES;self.status.text=[self.selectedGame isEqual:@"silksong"]?@"Ready for Silksong (GOG Mac, any version).":@"Ready for Hollow Knight (GOG Mac).";self.details.hidden=YES;}
 [self refresh];
 if(([NSProcessInfo.processInfo.arguments containsObject:@"--compiler-probe"]||[NSBundle.mainBundle.infoDictionary[@"HLRunProbeOnLaunch"] boolValue])&&private&&!self.probeRan)dispatch_async(dispatch_get_main_queue(),^{[self runProbe];});
}
- (UIButton *)button:(NSString *)title action:(SEL)action { UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem];UIButtonConfiguration *c;if(@available(iOS 26.0,*))c=[UIButtonConfiguration glassButtonConfiguration];else c=[UIButtonConfiguration filledButtonConfiguration];c.title=title;c.cornerStyle=UIButtonConfigurationCornerStyleMedium;b.configuration=c;[b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];return b; }
- (void)setBusy:(BOOL)busy text:(NSString *)text {self.busy=busy;UIApplication.sharedApplication.idleTimerDisabled=busy;self.choose.enabled=!busy;self.share.enabled=!busy;self.probe.enabled=!busy&&!self.probeRan&&[NSBundle.mainBundle.infoDictionary[@"HLPrivateCompilerProbe"] boolValue];self.status.text=text;}
- (void)refresh {
 NSDictionary *storage=[NSFileManager.defaultManager attributesOfFileSystemForPath:HLDocuments() error:nil];
 if(storage)self.report[@"storage"]=@{@"free_bytes":storage[NSFileSystemFreeSize]?:@0,@"total_bytes":storage[NSFileSystemSize]?:@0};
 NSData *data=[NSJSONSerialization dataWithJSONObject:self.report options:NSJSONWritingPrettyPrinted error:nil];self.details.text=[[NSString alloc]initWithData:data encoding:NSUTF8StringEncoding];HLWriteReport(self.report); }
- (void)chooseFolder {
 UIDocumentPickerViewController *picker=[[UIDocumentPickerViewController alloc]initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];picker.delegate=self;picker.allowsMultipleSelection=NO;[self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
 NSURL *selected=urls.firstObject;if(!selected)return;[self setBusy:YES text:@"Inspecting selected game folder…"];
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{BOOL access=[selected startAccessingSecurityScopedResource];NSURL *app=HLFindGame(selected);NSString *message;NSMutableDictionary *result=[NSMutableDictionary new];
  if(!app){message=@"Choose a folder containing a complete Mac game .app. Assets alone are not enough.";result[@"valid"]=@NO;}
  else {NSDictionary *info=[NSDictionary dictionaryWithContentsOfURL:[app URLByAppendingPathComponent:@"Contents/Info.plist"]];NSDictionary *profile=nil;
   for(NSString *key in @[@"hollow-knight",@"silksong"]){NSDictionary *candidate=HLJSON([NSBundle.mainBundle URLForResource:key withExtension:@"json" subdirectory:@"Profiles"]);if([info[@"CFBundleExecutable"] isEqual:candidate[@"executable"]]){profile=candidate;break;}}
   if(!profile){message=@"This folder does not contain Hollow Knight or Silksong (Mac .app).";result[@"valid"]=@NO;}
   else {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSMutableArray *missing=[NSMutableArray new];
    for(NSString *rel in profile[@"native_sha256"]){
     NSString *p=[[app URLByAppendingPathComponent:[@"Contents/" stringByAppendingString:rel]] path];
     if(![fm fileExistsAtPath:p])[missing addObject:rel];
    }
    NSURL *managedFolder=[app URLByAppendingPathComponent:@"Contents/Resources/Data/Managed"];
    if(![fm fileExistsAtPath:[managedFolder URLByAppendingPathComponent:@"mscorlib.dll"].path])[missing addObject:@"Resources/Data/Managed/mscorlib.dll"];
    NSArray *actual=[fm contentsOfDirectoryAtPath:managedFolder.path error:nil];
    NSUInteger dllCount=0;for(NSString *entry in actual)if([entry.pathExtension.lowercaseString isEqual:@"dll"])dllCount++;
    result[@"game"]=profile[@"id"];result[@"detected_version"]=info[@"CFBundleShortVersionString"]?:@"unknown";result[@"dll_count"]=@(dllCount);result[@"missing"]=missing;result[@"valid"]=@(missing.count==0&&dllCount>0);
    message=missing.count?[@"Missing required Mac binaries: " stringByAppendingString:[missing componentsJoinedByString:@", "]]:@"Mac game structure verified.";
   }
  }
  if([result[@"valid"] boolValue]&&![result[@"game"] isEqual:self.selectedGame]){result[@"valid"]=@NO;message=@"This folder belongs to the other game. Choose the matching game on the home screen.";}
  if([result[@"valid"] boolValue]&&([NSBundle.mainBundle.infoDictionary[@"HLBuilderSupportAvailable"] boolValue]||[NSBundle.mainBundle.infoDictionary[@"HLCompilerStage"] boolValue])){
   BOOL stage=[NSBundle.mainBundle.infoDictionary[@"HLCompilerStage"] boolValue];NSString *stem=[self.selectedGame isEqual:@"silksong"]?@"Silksong":@"HollowKnight";
   NSString *ext=HLIsLiveContainer()?@"ipa":@"tipa";
   NSURL *output=HLNextExport([NSString stringWithFormat:@"%@-%@.%@",stem,stage?@"Game":@"CompilerStage",ext]);NSError *error=nil;NSDictionary *build=nil;
   void(^progress)(NSString *)=^(NSString *text){[[text stringByAppendingString:@"\n"] writeToFile:[HLDocuments() stringByAppendingPathComponent:@"Export-progress.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];dispatch_async(dispatch_get_main_queue(),^{self.status.text=text;});};
   [[NSString stringWithFormat:@"Starting export from %@",app.path] writeToFile:[HLDocuments() stringByAppendingPathComponent:@"Export-progress.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
   BOOL okay=stage?HLFinishHollowKnightGameIPA(app,output,progress,&build,&error):HLCreateGameCompilerIPA(self.selectedGame,app,output,progress,&build,&error);
   result[@"build"]=build?:@{};result[@"ipa_exported"]=@(okay);
   if(okay){self.report[@"last_export_path"]=output.path;message=[NSString stringWithFormat:@"Export complete: %@\nSaved in Hollow Builder Exports.",output.lastPathComponent];
    NSString *installHint=HLIsLiveContainer()?(stage?@"Import the game IPA into LiveContainer (JIT disabled), then launch and play.":@"Import the compiler IPA into LiveContainer (JIT disabled), open it until AOT finishes, then select the game folder again."):(stage?@"Share or open this .tipa in TrollStore to install Silksong directly!":@"Share or open this CompilerStage .tipa in TrollStore, launch it until AOT finishes, then select the game folder again to export the final game.");
    dispatch_async(dispatch_get_main_queue(),^{UIAlertController *notice=[UIAlertController alertControllerWithTitle:@"Package Ready" message:installHint preferredStyle:UIAlertControllerStyleAlert];[notice addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleDefault handler:nil]];[notice addAction:[UIAlertAction actionWithTitle:@"Share to TrollStore / Files" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){UIActivityViewController *share=[[UIActivityViewController alloc]initWithActivityItems:@[output] applicationActivities:nil];share.popoverPresentationController.sourceView=self.share;[self presentViewController:share animated:YES completion:nil];}]];[self presentViewController:notice animated:YES completion:nil];});
   }else message=error.localizedDescription?:@"Build did not complete; originals were preserved.";
  }
  if(access)[selected stopAccessingSecurityScopedResource];dispatch_async(dispatch_get_main_queue(),^{self.report[@"selected_folder_validation"]=result;[self setBusy:NO text:message];[self refresh];});
 });
}
- (void)runProbe {
 if(self.busy||self.probeRan)return;
 self.probeRan=YES;[self setBusy:YES text:@"Running on-device AOT compiler (with resume)…"];
 NSURL *root=NSBundle.mainBundle.bundleURL;NSString *managed=[[root URLByAppendingPathComponent:([NSBundle.mainBundle.infoDictionary[@"HLOriginalCoreBootstrap"] boolValue]?@"Compiler/OriginalManaged":@"Compiler/Managed")] path];NSString *runtime=[[root URLByAppendingPathComponent:@"Frameworks/libmonobdwgc-2.0.dylib"] path];NSString *work=[HLDocuments() stringByAppendingPathComponent:@"CompilerProbe"];[NSFileManager.defaultManager createDirectoryAtPath:work withIntermediateDirectories:YES attributes:nil error:nil];BOOL compileCore=[NSBundle.mainBundle.infoDictionary[@"HLCompileOriginalCore"] boolValue];NSString *fixture=[work stringByAppendingPathComponent:compileCore?@"mscorlib.dll":@"CompilerFixture.dll"];[NSFileManager.defaultManager removeItemAtPath:fixture error:nil];[NSFileManager.defaultManager copyItemAtPath:(compileCore?[managed stringByAppendingPathComponent:@"mscorlib.dll"]:[[root URLByAppendingPathComponent:@"Compiler/CompilerFixture.dll"] path]) toPath:fixture error:nil];
 NSString *filtered=[work stringByAppendingPathComponent:@"CompilerInputs"];NSString *search=managed;
 if([NSBundle.mainBundle.infoDictionary[@"HLCompileGameAssemblies"] count]){
  NSString *original=[managed stringByAppendingPathComponent:@"UnityEngine.CoreModule.dll"];NSError *error=nil;NSString *digest=HLHash([NSURL fileURLWithPath:original],&error);
  NSDictionary *adaptation=HLCompilerAdaptation();NSUInteger flagOffset=[adaptation[@"unity_core_flag_offset"] unsignedIntegerValue];
  if(!error&&[digest isEqual:adaptation[@"unity_core_sha256"]]){
   NSMutableData *data=[NSMutableData dataWithContentsOfFile:original];
   if(data.length>flagOffset&&((uint8_t *)data.bytes)[flagOffset]==0){
    ((uint8_t *)data.mutableBytes)[flagOffset]=4;[NSFileManager.defaultManager createDirectoryAtPath:filtered withIntermediateDirectories:YES attributes:nil error:nil];
    if([data writeToFile:[filtered stringByAppendingPathComponent:@"UnityEngine.CoreModule.dll"] atomically:YES])search=[NSString stringWithFormat:@"%@:%@",filtered,managed];
   }
  } else {
   NSLog(@"HL: UnityEngine.CoreModule.dll differs from baseline; skipping static EnumEquals flag patch.");
  }
 }
 self.report[@"compiler_probe"]=@{@"stage":@"starting",@"aot_mode":@5,@"jit_enabled":@NO};[self refresh];
 dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
  NSString *log=[HLDocuments() stringByAppendingPathComponent:@"CompilerProbe.log"];int fd=open(log.fileSystemRepresentation,O_CREAT|O_TRUNC|O_WRONLY,0600);if(fd>=0){dup2(fd,STDOUT_FILENO);dup2(fd,STDERR_FILENO);close(fd);}setvbuf(stdout,NULL,_IONBF,0);setvbuf(stderr,NULL,_IONBF,0);
  setenv("MONO_PATH",search.UTF8String,1);setenv("MONO_CFG_DIR",work.UTF8String,1);setenv("MONO_LOG_LEVEL","warning",1);setenv("MONO_LOG_MASK","aot",1);setenv("TMPDIR",work.UTF8String,1);
  NSMutableDictionary *result=[@{@"stage":@"runtime-load",@"aot_mode":@5,@"jit_enabled":@NO} mutableCopy];self.report[@"compiler_probe"]=result;HLWriteReport(self.report);
  void *h=dlopen(runtime.UTF8String,RTLD_NOW|RTLD_GLOBAL);
  if(!h){const char *e=dlerror();result[@"error"]=e?@(e):@"Runtime load failed";}
  else {void(*mode)(int)=dlsym(h,"mono_jit_set_aot_mode");void(*dirs)(const char*,const char*)=dlsym(h,"mono_set_dirs");void(*assemblies)(const char*)=dlsym(h,"mono_set_assemblies_path");int(*mainfn)(int,char**)=dlsym(h,"mono_main");
   if(!mode||!mainfn){result[@"error"]=@"Required Mono entry points are missing";}
   else {BOOL originalCore=[NSBundle.mainBundle.infoDictionary[@"HLOriginalCoreBootstrap"] boolValue];mode(originalCore?0:5);
    result[@"original_core_bootstrap"]=@(originalCore);result[@"aot_mode"]=@(originalCore?0:5);result[@"compiling_original_core"]=@(compileCore);
    Dl_info image={0};dladdr((void *)mainfn,&image);
    NSDictionary *adapt=HLCompilerAdaptation();
    int *flag=(int *)((unsigned char *)image.dli_fbase+[adapt[@"flag_offset"] unsignedIntegerValue]);
    int(*isCompiling)(void)=dlsym(h,"mono_jit_aot_compiling");
    if(originalCore){if(!isCompiling||isCompiling()!=0){result[@"error"]=@"Compiler-state guard failed before bootstrap";[self completeProbe:result];return;}*flag=1;if(isCompiling()!=1){result[@"error"]=@"Could not enable compiler bootstrap";[self completeProbe:result];return;}}
    if(dirs)dirs(managed.UTF8String,work.UTF8String);if(assemblies)assemblies(search.UTF8String);
    void *(*initialize)(const char *,const char *)=dlsym(h,"mono_jit_init_version_for_test_only");
    result[@"stage"]=@"bootstrap-init";HLWriteReport(self.report);
    if(!initialize){result[@"error"]=@"Runtime initialization entry missing";[self completeProbe:result];return;}
    unsigned int (*defaultOpts)(const char *)=dlsym(h,"mono_parse_default_optimizations");
    unsigned int opts=defaultOpts?defaultOpts(NULL):0;
    void (*setDefaults)(int,unsigned int)=dlsym(h,"mono_set_defaults");if(setDefaults)setDefaults(0,opts);
    void *domain=initialize("LoaderCompilerBootstrap","v4.0.30319");
    result[@"bootstrap_initialized"]=@(domain!=NULL);result[@"stage"]=@"compiler-call";HLWriteReport(self.report);
    unsigned char *entry=(unsigned char *)image.dli_fbase+[adapt[@"entry_offset"] unsignedIntegerValue];
    NSData *expected=HLHexBytes(adapt[@"entry_guard"]);
    if(expected.length!=8||memcmp(entry,expected.bytes,expected.length)){result[@"error"]=@"Mono compiler entry signature mismatch (Mono runtime updated?)";[self completeProbe:result];return;}
    void *(*openAssembly)(void *,const char *)=dlsym(h,"mono_domain_assembly_open");
    int (*compileAssembly)(void *,unsigned int,const char *,void **)=(void *)entry;void *compilerState=NULL;
    if(!isCompiling||isCompiling()!=(originalCore?1:0)){result[@"error"]=@"Unexpected compiler state";[self completeProbe:result];return;}
    *flag=1;
    NSString *toolchain=[[[root URLByAppendingPathComponent:@"Frameworks/libHollowToolchain.dylib"] path] copy];
    void *tools=dlopen(toolchain.UTF8String,RTLD_NOW|RTLD_LOCAL);
    int (*assemble)(const char *,const char *)=tools?dlsym(tools,"HLAssemble"):NULL;
    int (*link)(const char *,const char *)=tools?dlsym(tools,"HLLink"):NULL;
    if(!assemble||!link){const char *error=dlerror();result[@"toolchain_error"]=error?@(error):@"Toolchain entry missing";[self completeProbe:result];return;}
    NSString *coreLib=[fixture stringByAppendingString:@".dylib"];
    NSFileManager *fm=NSFileManager.defaultManager;
    BOOL coreReady=compileCore&&[[fm attributesOfItemAtPath:coreLib error:nil] fileSize]>32;
    if(!coreReady){
     void *assemblyInput=openAssembly?openAssembly(domain,fixture.UTF8String):NULL;
     if(!assemblyInput){result[@"error"]=@"mscorlib could not be loaded";[self completeProbe:result];return;}
     dispatch_async(dispatch_get_main_queue(),^{self.status.text=@"Compiling mscorlib.dll (step 1)…";});
     const char *flags="full,interp,nopagetrampolines,asmonly,ntrampolines=65536,nrgctx-trampolines=16384,nimt-trampolines=8192,nunbox-arbitrary-trampolines=8192";
     NSString *outputAssembly=[fixture stringByAppendingString:@".s"];
     NSString *extra=[NSBundle.mainBundle.infoDictionary[@"HLGameProfile"] isEqual:@"silksong"]?@",ngsharedvt-trampolines=32768,nftnptr-arg-trampolines=8192":@"";
     NSString *compilerFlags=[NSString stringWithFormat:@"%s%@,outfile=%@",flags,extra,outputAssembly];
     int rc=compileAssembly(assemblyInput,opts,compilerFlags.UTF8String,&compilerState);
     unsigned long long bytes=[[fm attributesOfItemAtPath:outputAssembly error:nil] fileSize];
     if(rc!=0||bytes<=128){result[@"error"]=@"mscorlib AOT failed";[self completeProbe:result];return;}
     if(compileCore&&!HLAdaptSilksongCore(outputAssembly,nil)){result[@"error"]=@"Silksong core type-dispatch adaptation failed";[self completeProbe:result];return;}
     NSString *object=[fixture stringByAppendingString:@".o"];
     int ar=assemble(outputAssembly.UTF8String,object.UTF8String);
     int lr=(ar==0)?link(object.UTF8String,coreLib.UTF8String):-1;
     [fm removeItemAtPath:outputAssembly error:nil];[fm removeItemAtPath:object error:nil];
     if(ar!=0||lr!=0||[[fm attributesOfItemAtPath:coreLib error:nil] fileSize]<=32){result[@"error"]=@"mscorlib assemble/link failed";[self completeProbe:result];return;}
    }
    result[@"original_core_native_library_built"]=@YES;result[@"native_library_path"]=coreLib;result[@"stage"]=@"original-core-built";
    NSArray *targets=NSBundle.mainBundle.infoDictionary[@"HLCompileGameAssemblies"];NSMutableArray *rows=[NSMutableArray new];result[@"game_assemblies"]=rows;
    NSUInteger idx=0,total=targets.count;
    for(NSString *name in targets){@autoreleasepool{
     idx++;
     if(![name.pathExtension isEqual:@"dll"]||![name.lastPathComponent isEqual:name]){result[@"batch_error"]=@"Invalid assembly target";break;}
     NSMutableDictionary *row=[@{@"name":name,@"stage":@"checking"} mutableCopy];[rows addObject:row];
     NSString *nativePath=[work stringByAppendingPathComponent:[name stringByAppendingString:@".dylib"]];
     unsigned long long existingSize=[[fm attributesOfItemAtPath:nativePath error:nil] fileSize];
     if(existingSize>32){
      row[@"stage"]=@"built";row[@"resumed"]=@YES;row[@"native_bytes"]=@(existingSize);
      continue;
     }
     result[@"stage"]=@"game-assembly-conversion";HLWriteReport(self.report);
     dispatch_async(dispatch_get_main_queue(),^{self.status.text=[NSString stringWithFormat:@"AOT (%lu/%lu): %@",(unsigned long)idx,(unsigned long)total,name];});
     NSString *input=[([name isEqual:@"UnityEngine.CoreModule.dll"]&&[fm fileExistsAtPath:[filtered stringByAppendingPathComponent:name]]?filtered:managed) stringByAppendingPathComponent:name],*output=[work stringByAppendingPathComponent:[name stringByAppendingString:@".s"]];
     void *gameAssembly=openAssembly(domain,input.UTF8String);if(!gameAssembly){row[@"error"]=@"Could not open assembly";break;}
     NSString *options=[@"full,interp,nopagetrampolines,asmonly,outfile=" stringByAppendingString:output];void *state=NULL;row[@"stage"]=@"compiling";
     int code=compileAssembly(gameAssembly,opts,options.UTF8String,&state);row[@"compiler_return_code"]=@(code);row[@"assembly_bytes"]=@([[fm attributesOfItemAtPath:output error:nil] fileSize]);
     if(code||![row[@"assembly_bytes"] unsignedLongLongValue]){row[@"error"]=@"Compiler did not emit assembly";break;}
     NSString *objectPath=[work stringByAppendingPathComponent:[name stringByAppendingString:@".o"]];
     row[@"stage"]=@"assembling";int assembled=assemble(output.UTF8String,objectPath.UTF8String);row[@"assembler_return_code"]=@(assembled);
     [fm removeItemAtPath:output error:nil];
     if(assembled)break;
     row[@"stage"]=@"linking";int linked=link(objectPath.UTF8String,nativePath.UTF8String);row[@"linker_return_code"]=@(linked);
     [fm removeItemAtPath:objectPath error:nil];
     if(linked)break;
     row[@"native_bytes"]=@([[fm attributesOfItemAtPath:nativePath error:nil] fileSize]);row[@"stage"]=@"built";HLWriteReport(self.report);
    }}
    result[@"stage"]=@"game-assembly-batch-returned";[self completeProbe:result];return;
   }
  }
  [self completeProbe:result];
 });
}
- (void)completeProbe:(NSDictionary *)result {
 self.report[@"compiler_probe"]=result;
 if([NSBundle.mainBundle.infoDictionary[@"HLCompilerStage"] boolValue]){NSArray *targets=NSBundle.mainBundle.infoDictionary[@"HLCompileGameAssemblies"];NSArray *rows=result[@"game_assemblies"];BOOL ready=[result[@"original_core_native_library_built"] boolValue]&&rows.count==targets.count;for(NSDictionary *row in rows)if(![row[@"stage"] isEqual:@"built"])ready=NO;self.report[@"compiler_code_ready"]=@(ready);[[NSJSONSerialization dataWithJSONObject:self.report options:NSJSONWritingPrettyPrinted error:nil] writeToFile:[HLDocuments() stringByAppendingPathComponent:@"CompilerBuild.json"] atomically:YES];if(ready){HLWriteReport(self.report);dispatch_async(dispatch_get_main_queue(),^{[self setBusy:NO text:@"Native game code is ready! Tap 'Choose original game folder' to export your playable Silksong package."];[self refresh];});return;}}
 HLWriteReport(self.report);
 self.probeRan=NO;
 dispatch_async(dispatch_get_main_queue(),^{[self setBusy:NO text:result[@"error"]?:@"Compiler paused or failed. Tap Resume or reopen app to continue from last completed DLL."];[self refresh];});
}
- (void)shareReport { [self refresh];NSMutableArray *items=[NSMutableArray arrayWithObject:[NSURL fileURLWithPath:[HLDocuments() stringByAppendingPathComponent:@"Loader-report.json"]]];NSString *last=self.report[@"last_export_path"];if(last&&[NSFileManager.defaultManager fileExistsAtPath:last])[items addObject:[NSURL fileURLWithPath:last]];NSURL *log=[NSURL fileURLWithPath:[HLDocuments() stringByAppendingPathComponent:@"CompilerProbe.log"]];if([NSFileManager.defaultManager fileExistsAtPath:log.path])[items addObject:log];UIActivityViewController *sheet=[[UIActivityViewController alloc]initWithActivityItems:items applicationActivities:nil];sheet.popoverPresentationController.sourceView=self.share;[self presentViewController:sheet animated:YES completion:nil]; }
@end
@interface HLSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property(nonatomic,strong) UIWindow *window;
@end
@implementation HLSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
 self.window=[[UIWindow alloc]initWithWindowScene:(UIWindowScene *)scene];BOOL home=[NSBundle.mainBundle.infoDictionary[@"HLBuilderSupportAvailable"] boolValue]&&![NSBundle.mainBundle.infoDictionary[@"HLBuildCompilerStageProbe"] boolValue]&&![NSBundle.mainBundle.infoDictionary[@"HLCompilerStage"] boolValue];UIViewController *root=home?[NSClassFromString(@"HLHomeController") new]:[HLController new];self.window.rootViewController=[[UINavigationController alloc]initWithRootViewController:root];[self.window makeKeyAndVisible];
}
@end
@interface HLAppDelegate : UIResponder <UIApplicationDelegate> @end
@implementation HLAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {fprintf(stderr,"HL loader application started\n");return YES;}
- (UISceneConfiguration *)application:(UIApplication *)app configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {UISceneConfiguration *config=[[UISceneConfiguration alloc]initWithName:@"Loader" sessionRole:session.role];config.delegateClass=HLSceneDelegate.class;return config;}
@end
int main(int argc,char **argv) {@autoreleasepool{fprintf(stderr,"HL native main started\n");return UIApplicationMain(argc,argv,nil,NSStringFromClass(HLAppDelegate.class));}}
