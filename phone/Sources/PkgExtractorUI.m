#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
extern BOOL PXExtractPackage(NSURL *,NSURL *,void(^)(NSString *),NSDictionary **,NSError **);
@interface PXController:UIViewController<UIDocumentPickerDelegate>
@property UILabel *status;@property UIButton *choose;@property UIButton *folder;@property BOOL busy;@property NSURL *pendingPackage;
@end
@implementation PXController
- (void)viewDidLoad{[super viewDidLoad];self.title=@"PKG / DMG Extractor";self.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;self.view.backgroundColor=[UIColor colorWithRed:.04 green:.07 blue:.12 alpha:1];UIStackView *stack=[UIStackView new];stack.axis=UILayoutConstraintAxisVertical;stack.spacing=26;stack.translatesAutoresizingMaskIntoConstraints=NO;[self.view addSubview:stack];UIImageView *icon=[[UIImageView alloc]initWithImage:[UIImage systemImageNamed:@"shippingbox.and.arrow.backward.fill"]];icon.contentMode=UIViewContentModeScaleAspectFit;icon.tintColor=UIColor.systemTealColor;[icon.heightAnchor constraintEqualToConstant:96].active=YES;[stack addArrangedSubview:icon];UILabel *title=[UILabel new];title.text=@"From .pkg / .dmg\nto game folder.";title.numberOfLines=0;title.font=[UIFont systemFontOfSize:32 weight:UIFontWeightBold];[stack addArrangedSubview:title];UILabel *intro=[UILabel new];intro.text=@"Extract your macOS .pkg or HFS+ .dmg of Hollow Knight or Silksong directly on this iPhone. Then select the extracted .app folder in Hollow Builder.";intro.numberOfLines=0;[stack addArrangedSubview:intro];UIButtonConfiguration *config;if(@available(iOS 26.0,*))config=[UIButtonConfiguration prominentGlassButtonConfiguration];else config=[UIButtonConfiguration filledButtonConfiguration];config.title=@"Choose .pkg or .dmg";self.choose=[UIButton buttonWithConfiguration:config primaryAction:nil];[self.choose addTarget:self action:@selector(selectPackage) forControlEvents:UIControlEventTouchUpInside];[stack addArrangedSubview:self.choose];UIButtonConfiguration *folderConfig=[UIButtonConfiguration tintedButtonConfiguration];folderConfig.title=@"Choose containing folder instead";folderConfig.subtitle=@"Open its folder, then tap Open at top-right.";self.folder=[UIButton buttonWithConfiguration:folderConfig primaryAction:nil];[self.folder addTarget:self action:@selector(selectFolder) forControlEvents:UIControlEventTouchUpInside];[stack addArrangedSubview:self.folder];self.status=[UILabel new];self.status.numberOfLines=0;self.status.text=@"Supports GOG Mac .pkg and UDIF/Raw HFS+ .dmg (zlib, bzip2, LZFSE, LZMA). Original files stay unchanged.";self.status.font=[UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];[stack addArrangedSubview:self.status];UILayoutGuide *safe=self.view.safeAreaLayoutGuide;[NSLayoutConstraint activateConstraints:@[[stack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:26],[stack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-26],[stack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:28],[stack.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-20]]];}
- (BOOL)isSupportedArchive:(NSURL *)url {
 NSString *ext=url.pathExtension.lowercaseString;
 return [ext isEqual:@"pkg"]||[ext isEqual:@"dmg"];
}
- (void)selectPackage{
 if(self.busy)return;
 UIDocumentPickerViewController *picker=[[UIDocumentPickerViewController alloc]initForOpeningContentTypes:@[UTTypeItem,UTTypeContent,UTTypeData,UTTypeArchive,UTTypeDiskImage] asCopy:YES];
 picker.allowsMultipleSelection=NO;picker.shouldShowFileExtensions=YES;picker.delegate=self;picker.modalPresentationStyle=UIModalPresentationFullScreen;self.status.text=@"Tap your .pkg or .dmg file to import a local copy.";
 [self presentViewController:picker animated:YES completion:nil];
}
- (void)selectFolder{
 if(self.busy)return;
 UIDocumentPickerViewController *picker=[[UIDocumentPickerViewController alloc]initForOpeningContentTypes:@[UTTypeFolder] asCopy:NO];
 picker.allowsMultipleSelection=NO;picker.delegate=self;self.status.text=@"Browse to the folder containing your .pkg or .dmg, then tap Open at the top-right.";
 [self presentViewController:picker animated:YES completion:nil];
}
- (void)showSelectionError:(NSString *)message{
 self.status.text=message;
 UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"Choose a .pkg or .dmg" message:message preferredStyle:UIAlertControllerStyleAlert];
 [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
 [self presentViewController:alert animated:YES completion:nil];
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller{self.pendingPackage=nil;}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls{
 NSURL *selected=urls.firstObject;if(!selected)return;
 BOOL access=[selected startAccessingSecurityScopedResource];
 if(self.pendingPackage){NSURL *package=self.pendingPackage;self.pendingPackage=nil;if(access)[selected stopAccessingSecurityScopedResource];[self extractPackage:package scope:selected];return;}
 NSNumber *directory=nil;[selected getResourceValue:&directory forKey:NSURLIsDirectoryKey error:nil];
 if(directory.boolValue && ![self isSupportedArchive:selected]){
  NSError *error=nil;NSArray *items=[NSFileManager.defaultManager contentsOfDirectoryAtURL:selected includingPropertiesForKeys:@[NSURLIsRegularFileKey] options:0 error:&error];
  NSMutableArray<NSURL *> *packages=[NSMutableArray new];
  for(NSURL *item in items){NSNumber *regular=nil;[item getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];if(regular.boolValue&&[self isSupportedArchive:item])[packages addObject:item];}
  if(access)[selected stopAccessingSecurityScopedResource];
  if(!packages.count){[self showSelectionError:error.localizedDescription?:@"No .pkg or .dmg files found in that folder."];return;}
  if(packages.count==1){[self extractPackage:packages.firstObject scope:selected];return;}
  UIAlertController *list=[UIAlertController alertControllerWithTitle:@"Select a package" message:nil preferredStyle:UIAlertControllerStyleAlert];
  for(NSURL *item in packages)[list addAction:[UIAlertAction actionWithTitle:item.lastPathComponent style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){[self extractPackage:item scope:selected];}]];
  [list addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];[self presentViewController:list animated:YES completion:nil];return;
 }
 if(access)[selected stopAccessingSecurityScopedResource];
 if(directory.boolValue||![self isSupportedArchive:selected]){[self showSelectionError:@"Select a macOS .pkg or .dmg file."];return;}
 self.pendingPackage=selected;[self selectFolder];
}
- (void)extractPackage:(NSURL *)source scope:(NSURL *)scope{
 if(self.busy)return;
 BOOL access=[scope startAccessingSecurityScopedResource];
 self.busy=YES;self.choose.enabled=NO;self.folder.enabled=NO;UIApplication.sharedApplication.idleTimerDisabled=YES;self.status.text=@"Checking package and available storage…";dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{NSString *apps=NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent,*base=[apps.lastPathComponent isEqual:@"Applications"]?apps.stringByDeletingLastPathComponent:NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,NSUserDomainMask,YES).firstObject;NSNumber *scopeDirectory=nil;[scope getResourceValue:&scopeDirectory forKey:NSURLIsDirectoryKey error:nil];NSString *parent=scopeDirectory.boolValue?scope.path:[base stringByAppendingPathComponent:@"Extracted Games"];NSFileManager *fm=NSFileManager.defaultManager;NSError *error=nil;BOOL prepared=[fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&error];NSString *name=[source.lastPathComponent.stringByDeletingPathExtension stringByReplacingOccurrencesOfString:@"/" withString:@"-"];if(name.length>100)name=[name substringToIndex:100];NSString *folder=[parent stringByAppendingPathComponent:name];NSUInteger count=2;while([fm fileExistsAtPath:folder])folder=[parent stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%lu",name,(unsigned long)count++]];NSDictionary *report=nil;BOOL okay=prepared&&PXExtractPackage(source,[NSURL fileURLWithPath:folder isDirectory:YES],^(NSString *message){dispatch_async(dispatch_get_main_queue(),^{self.status.text=message;});},&report,&error);if(access)[scope stopAccessingSecurityScopedResource];if(okay)[[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil] writeToFile:[folder stringByAppendingPathComponent:@"Extraction-report.json"] atomically:YES];dispatch_async(dispatch_get_main_queue(),^{self.busy=NO;self.choose.enabled=YES;self.folder.enabled=YES;UIApplication.sharedApplication.idleTimerDisabled=NO;self.status.text=okay?[NSString stringWithFormat:@"Extraction complete. Game folder saved in %@. Choose this folder in the game builder.",folder]:error.localizedDescription?:@"Extraction failed; the original package is preserved.";UIAlertController *notice=[UIAlertController alertControllerWithTitle:okay?@"Game folder ready":@"Could not extract package" message:self.status.text preferredStyle:UIAlertControllerStyleAlert];[notice addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleDefault handler:nil]];[self presentViewController:notice animated:YES completion:nil];});});}
@end
