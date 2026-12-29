#import <Foundation/Foundation.h>

// The tweak's own HTTPS client (Mbed TLS 3.6, with its own CA bundle), as TubeX makes its YouTube requests: the system's
// networking on iOS 3 - 6 can't reach YouTube any more (old TLS, old certificates), and its TLS fingerprint is not
// what YouTube expects from the clients the tweak speaks as.

#ifdef __cplusplus
extern "C" {
#endif
// whether the TLS stack could be set up (CA bundle found, random generator seeded)
__attribute__((visibility("default"))) BOOL TRTLSAvailable(void);
// one HTTPS request: the body of the answer (chunked replies put together), or nil with *error set
__attribute__((visibility("default"))) NSData *TRTLSRequest(NSString *method, NSURL *url, NSDictionary *headers, NSData *body, NSTimeInterval timeout,
                                                          NSInteger *status, NSDictionary **responseHeaders, NSString **error);
// an NSURLRequest through TRTLSRequest; when the own TLS can't do it, through the system's networking
__attribute__((visibility("default"))) NSData *TRTLSSendRequest(NSURLRequest *request, NSInteger *status);
#ifdef __cplusplus
}
#endif
