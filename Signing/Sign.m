// macOS-only local build tool. Use Security.framework's signing SPI with an in-memory identity.
// No certificate trust or user keychain settings are changed.
#import <Foundation/Foundation.h>
#import <Security/Security.h>
extern CFStringRef const kSecCodeSignerIdentity;
extern CFStringRef const kSecCodeSignerRequirements;
extern OSStatus SecCodeSignerCreate(CFDictionaryRef, SecCSFlags, CFTypeRef *);
extern OSStatus SecCodeSignerAddSignatureWithErrors(CFTypeRef,SecStaticCodeRef,SecCSFlags,CFErrorRef *);
static void check(OSStatus s) {
    if (s) {NSLog(@"Signing error %d: %@", (int)s, CFBridgingRelease(SecCopyErrorMessageString(s,NULL))); exit(1);}
}
int main(int argc,const char **argv) {
    @autoreleasepool {
        if (argc!=4) return 1;
        NSData *p12 = [NSData dataWithContentsOfFile:@(argv[1])];
        NSData *requirements=[NSData dataWithContentsOfFile:@(argv[2])];
        NSURL *url=[NSURL fileURLWithPath:@(argv[3])];
        NSData *passData=[[NSFileHandle fileHandleWithStandardInput] readDataToEndOfFile];
        NSString *pass=[[NSString alloc] initWithData:passData encoding:NSUTF8StringEncoding];
        if(!requirements || !p12 || pass.length!=64)return 1;
        NSDictionary *opts=@{(__bridge id)kSecImportExportPassphrase:pass,(__bridge id)kSecImportToMemoryOnly:@YES};
        CFArrayRef raw=NULL;
        check(SecPKCS12Import((__bridge CFDataRef)p12,(__bridge CFDictionaryRef)opts,&raw));
        NSArray *items=CFBridgingRelease(raw);
        id identity=items.firstObject[(__bridge id)kSecImportItemIdentity];
        if(!identity)return 1;
        NSDictionary *params=@{(__bridge id)kSecCodeSignerIdentity:identity,(__bridge id)kSecCodeSignerRequirements:requirements};
        SecStaticCodeRef code=NULL;
        CFTypeRef signer=NULL;
        check(SecStaticCodeCreateWithPath((__bridge CFURLRef)url,0,&code));
        check(SecCodeSignerCreate((__bridge CFDictionaryRef)params,0,&signer));
        CFErrorRef error=NULL;
        OSStatus s=SecCodeSignerAddSignatureWithErrors(signer,code,0,&error);
        if(error)CFShow(error);
        check(s);
        CFRelease(code);CFRelease(signer);
        return 0;
    }
}
