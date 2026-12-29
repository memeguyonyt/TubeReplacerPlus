// TRTLS.m - the tweak's own HTTPS client on Mbed TLS 3.6 (see TRTLS.h)
// MRC. One request at a time: Mbed TLS is built without threading support, so its random generator and the shared
// configuration are only used under one lock.

#import "TRTLS.h"
#include <pthread.h>
#include <sys/time.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <netdb.h>
#include <fcntl.h>
#include <errno.h>
#include <unistd.h>

#include "mbedtls/ssl.h"
#include "mbedtls/net_sockets.h"
#include "mbedtls/entropy.h"
#include "mbedtls/ctr_drbg.h"
#include "mbedtls/x509_crt.h"
#include "mbedtls/error.h"
#include "mbedtls/platform_time.h"
#include "psa/crypto.h"

// MBEDTLS_PLATFORM_MS_TIME_ALT (TRTLSConfig.h): iOS before 10 has no clock_gettime
mbedtls_ms_time_t mbedtls_ms_time(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (mbedtls_ms_time_t)tv.tv_sec * 1000 + tv.tv_usec / 1000;
}

static pthread_mutex_t gTRTLSLock = PTHREAD_MUTEX_INITIALIZER;
static BOOL gTRTLSTried = NO, gTRTLSReady = NO;
static mbedtls_entropy_context gTRTLSEntropy;
static mbedtls_ctr_drbg_context gTRTLSDrbg;
static mbedtls_x509_crt gTRTLSCA;
static mbedtls_ssl_config gTRTLSConf;
static const char *gTRTLSALPN[] = { "http/1.1", NULL };

static NSString *TRTLSErr(int ret) {
    char buf[160]; buf[0] = 0;
    mbedtls_strerror(ret, buf, sizeof(buf));
    return [NSString stringWithFormat:@"%s (-0x%04x)", buf, (unsigned)-ret];
}

// under gTRTLSLock
static BOOL TRTLSSetup(NSString **error) {
    if (gTRTLSTried) {
        if (!gTRTLSReady && error) *error = @"TLS setup failed earlier";
        return gTRTLSReady;
    }
    gTRTLSTried = YES;
    if (psa_crypto_init() != PSA_SUCCESS) {
        if (error) *error = @"psa_crypto_init failed";
        return NO;
    }
    mbedtls_entropy_init(&gTRTLSEntropy);
    mbedtls_ctr_drbg_init(&gTRTLSDrbg);
    mbedtls_x509_crt_init(&gTRTLSCA);
    mbedtls_ssl_config_init(&gTRTLSConf);
    int ret = mbedtls_ctr_drbg_seed(&gTRTLSDrbg, mbedtls_entropy_func, &gTRTLSEntropy, (const unsigned char *)"TubeReplacer+", 13);
    if (ret) { if (error) *error = TRTLSErr(ret); return NO; }
    BOOL loaded = NO;
    for (NSString *p in @[ @"/Library/Application Support/TubeReplacer/cacert.pem", @"/var/jb/Library/Application Support/TubeReplacer/cacert.pem" ]) {
        if (![[NSFileManager defaultManager] fileExistsAtPath:p]) continue;
        if (mbedtls_x509_crt_parse_file(&gTRTLSCA, [p fileSystemRepresentation]) >= 0) { loaded = YES; break; }
    }
    if (!loaded) { if (error) *error = @"CA bundle missing"; return NO; }
    ret = mbedtls_ssl_config_defaults(&gTRTLSConf, MBEDTLS_SSL_IS_CLIENT, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
    if (ret) { if (error) *error = TRTLSErr(ret); return NO; }
    mbedtls_ssl_conf_authmode(&gTRTLSConf, MBEDTLS_SSL_VERIFY_REQUIRED);
    mbedtls_ssl_conf_ca_chain(&gTRTLSConf, &gTRTLSCA, NULL);
    mbedtls_ssl_conf_rng(&gTRTLSConf, mbedtls_ctr_drbg_random, &gTRTLSDrbg);
    mbedtls_ssl_conf_alpn_protocols(&gTRTLSConf, gTRTLSALPN);
    gTRTLSReady = YES;
    return YES;
}

BOOL TRTLSAvailable(void) {
    pthread_mutex_lock(&gTRTLSLock);
    BOOL ok = TRTLSSetup(NULL);
    pthread_mutex_unlock(&gTRTLSLock);
    return ok;
}

// a TCP connection with a time limit (connect() alone waits for minutes)
static int TRTLSConnect(const char *host, const char *port, NSTimeInterval timeout, NSString **error) {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    if (getaddrinfo(host, port, &hints, &res) != 0 || !res) { if (error) *error = @"DNS lookup failed"; return -1; }
    int fd = -1;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        int fl = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, fl | O_NONBLOCK);
        int r = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (r != 0 && errno == EINPROGRESS) {
            fd_set w; FD_ZERO(&w); FD_SET(fd, &w);
            struct timeval tv; tv.tv_sec = (long)timeout; tv.tv_usec = (int)((timeout - (long)timeout) * 1e6);
            r = select(fd + 1, NULL, &w, NULL, &tv) > 0 ? 0 : -1;
            if (r == 0) {
                int soerr = 0; socklen_t len = sizeof(soerr);
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &len);
                if (soerr) r = -1;
            }
        }
        if (r == 0) { fcntl(fd, F_SETFL, fl & ~O_NONBLOCK); break; }
        close(fd); fd = -1;
    }
    freeaddrinfo(res);
    if (fd < 0 && error) *error = @"could not connect";
    return fd;
}

// where the headers end ("\r\n\r\n"), NSNotFound while they haven't all come
static NSUInteger TRTLSHeaderEnd(NSData *d) {
    const unsigned char *b = [d bytes];
    NSUInteger n = [d length];
    if (n < 4) return NSNotFound;
    for (NSUInteger i = 0; i + 3 < n; i++) if (b[i] == '\r' && b[i + 1] == '\n' && b[i + 2] == '\r' && b[i + 3] == '\n') return i;
    return NSNotFound;
}

// chunked transfer coding -> the plain body
static NSData *TRTLSUnchunk(NSData *raw) {
    NSMutableData *out = [NSMutableData data];
    const char *b = [raw bytes];
    NSUInteger n = [raw length], i = 0;
    while (i < n) {
        NSUInteger e = i;
        while (e + 1 < n && !(b[e] == '\r' && b[e + 1] == '\n')) e++;
        if (e + 1 >= n) break;
        NSString *line = [[[NSString alloc] initWithBytes:b + i length:e - i encoding:NSASCIIStringEncoding] autorelease];
        unsigned long size = strtoul([[[line componentsSeparatedByString:@";"] objectAtIndex:0] UTF8String] ?: "0", NULL, 16);
        i = e + 2;
        if (size == 0) break;
        if (i + size > n) size = n - i;
        [out appendBytes:b + i length:size];
        i += size + 2;
    }
    return out;
}

NSData *TRTLSRequest(NSString *method, NSURL *url, NSDictionary *headers, NSData *body, NSTimeInterval timeout,
                     NSInteger *status, NSDictionary **responseHeaders, NSString **error) {
    if (status) *status = 0;
    if (responseHeaders) *responseHeaders = nil;
    NSString *host = [url host];
    if (![host length] || ![[[url scheme] lowercaseString] isEqualToString:@"https"]) {
        if (error) *error = @"not an https URL";
        return nil;
    }
    NSString *port = [url port] ? [[url port] stringValue] : @"443";
    NSString *path = [url path];
    if (![path length]) path = @"/";
    // keep the path's escapes as given (NSURL path decodes them)
    NSString *abs = [url absoluteString];
    NSRange hr = [abs rangeOfString:host];
    if (hr.location != NSNotFound) {
        NSString *rest = [abs substringFromIndex:NSMaxRange(hr)];
        NSRange sl = [rest rangeOfString:@"/"];
        NSRange qm = [rest rangeOfString:@"?"];
        if (sl.location != NSNotFound && (qm.location == NSNotFound || sl.location < qm.location)) {
            NSString *p = [rest substringFromIndex:sl.location];
            NSRange frag = [p rangeOfString:@"#"];
            if (frag.location != NSNotFound) p = [p substringToIndex:frag.location];
            NSRange q2 = [p rangeOfString:@"?"];
            path = q2.location != NSNotFound ? [p substringToIndex:q2.location] : p;
        }
    }
    NSString *target = [url query] ? [NSString stringWithFormat:@"%@?%@", path, [url query]] : path;

    NSMutableString *head = [NSMutableString stringWithFormat:@"%@ %@ HTTP/1.1\r\nHost: %@\r\n", method ?: @"GET", target, host];
    for (NSString *k in headers) {
        NSString *lk = [k lowercaseString];
        if ([lk isEqualToString:@"host"] || [lk isEqualToString:@"connection"] || [lk isEqualToString:@"accept-encoding"] || [lk isEqualToString:@"content-length"]) continue;
        [head appendFormat:@"%@: %@\r\n", k, [headers objectForKey:k]];
    }
    if (body) [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)[body length]];
    [head appendString:@"Accept-Encoding: identity\r\nConnection: close\r\n\r\n"];
    NSMutableData *req = [NSMutableData dataWithData:[head dataUsingEncoding:NSUTF8StringEncoding]];
    if (body) [req appendData:body];

    NSMutableData *raw = [NSMutableData data];
    NSString *err = nil;
    pthread_mutex_lock(&gTRTLSLock);
    if (!TRTLSSetup(&err)) {
        pthread_mutex_unlock(&gTRTLSLock);
        if (error) *error = err;
        return nil;
    }
    mbedtls_ssl_context ssl;
    mbedtls_net_context net;
    mbedtls_ssl_init(&ssl);
    mbedtls_net_init(&net);
    mbedtls_ssl_conf_read_timeout(&gTRTLSConf, (uint32_t)(timeout * 1000));
    int ret = mbedtls_ssl_setup(&ssl, &gTRTLSConf);
    if (!ret) ret = mbedtls_ssl_set_hostname(&ssl, [host UTF8String]);
    if (ret) err = TRTLSErr(ret);
    if (!err) {
        net.fd = TRTLSConnect([host UTF8String], [port UTF8String], timeout, &err);
    }
    if (!err) {
        mbedtls_ssl_set_bio(&ssl, &net, mbedtls_net_send, NULL, mbedtls_net_recv_timeout);
        while ((ret = mbedtls_ssl_handshake(&ssl)) != 0) {
            if (ret != MBEDTLS_ERR_SSL_WANT_READ && ret != MBEDTLS_ERR_SSL_WANT_WRITE) { err = [@"handshake: " stringByAppendingString:TRTLSErr(ret)]; break; }
        }
    }
    if (!err) {
        const unsigned char *p = [req bytes];
        size_t left = [req length];
        while (left) {
            ret = mbedtls_ssl_write(&ssl, p, left);
            if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE) continue;
            if (ret < 0) { err = [@"write: " stringByAppendingString:TRTLSErr(ret)]; break; }
            p += ret; left -= (size_t)ret;
        }
    }
    if (!err) {
        unsigned char buf[16384];
        long long want = -1; // the whole reply's length once the headers say it
        for (;;) {
            ret = mbedtls_ssl_read(&ssl, buf, sizeof(buf));
            if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE || ret == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) continue;
            if (ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY || ret == 0) break;
            if (ret < 0) {
                if (![raw length]) err = [@"read: " stringByAppendingString:TRTLSErr(ret)];
                break;
            }
            [raw appendBytes:buf length:ret];
            if (want < 0) {
                NSUInteger he = TRTLSHeaderEnd(raw);
                if (he != NSNotFound) {
                    NSString *hs = [[[NSString alloc] initWithData:[raw subdataWithRange:NSMakeRange(0, he)] encoding:NSISOLatin1StringEncoding] autorelease];
                    NSRange cl = [[hs lowercaseString] rangeOfString:@"content-length:"];
                    if (cl.location != NSNotFound) want = (long long)(he + 4) + [[[hs substringFromIndex:NSMaxRange(cl)] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] longLongValue];
                }
            }
            if (want >= 0 && (long long)[raw length] >= want) break;
        }
        mbedtls_ssl_close_notify(&ssl);
    }
    mbedtls_ssl_free(&ssl);
    mbedtls_net_free(&net);
    pthread_mutex_unlock(&gTRTLSLock);

    if (err) { if (error) *error = err; return nil; }
    NSUInteger he = TRTLSHeaderEnd(raw);
    if (he == NSNotFound) { if (error) *error = @"no reply"; return nil; }
    NSString *hs = [[[NSString alloc] initWithData:[raw subdataWithRange:NSMakeRange(0, he)] encoding:NSISOLatin1StringEncoding] autorelease];
    NSArray *lines = [hs componentsSeparatedByString:@"\r\n"];
    NSArray *first = [([lines count] ? [lines objectAtIndex:0] : @"") componentsSeparatedByString:@" "];
    if (status && [first count] > 1) *status = [[first objectAtIndex:1] integerValue];
    NSMutableDictionary *rh = [NSMutableDictionary dictionary];
    for (NSUInteger i = 1; i < [lines count]; i++) {
        NSString *l = [lines objectAtIndex:i];
        NSRange c = [l rangeOfString:@":"];
        if (c.location == NSNotFound) continue;
        NSString *k = [[l substringToIndex:c.location] lowercaseString];
        NSString *v = [[l substringFromIndex:c.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *had = [rh objectForKey:k];
        [rh setObject:had ? [NSString stringWithFormat:@"%@, %@", had, v] : v forKey:k];
    }
    if (responseHeaders) *responseHeaders = rh;
    NSData *bodyData = [raw subdataWithRange:NSMakeRange(he + 4, [raw length] - he - 4)];
    if ([[[rh objectForKey:@"transfer-encoding"] lowercaseString] rangeOfString:@"chunked"].location != NSNotFound) bodyData = TRTLSUnchunk(bodyData);
    return bodyData;
}

NSData *TRTLSSendRequest(NSURLRequest *request, NSInteger *status) {
    if (status) *status = 0;
    NSString *err = nil;
    if ([[[[request URL] scheme] lowercaseString] isEqualToString:@"https"] && TRTLSAvailable()) {
        NSTimeInterval t = [request timeoutInterval] > 0 ? [request timeoutInterval] : 20;
        NSData *d = TRTLSRequest([request HTTPMethod] ?: @"GET", [request URL], [request allHTTPHeaderFields], [request HTTPBody], t, status, NULL, &err);
        if (d) return d;
        NSLog(@"[TubeReplacer] own TLS failed for %@ (%@), using the system's networking", [[request URL] host], err ?: @"?");
    }
    NSMutableURLRequest *m = [[request mutableCopy] autorelease];
    [m setHTTPShouldHandleCookies:NO];
    NSURLResponse *resp = nil;
    NSData *d = [NSURLConnection sendSynchronousRequest:m returningResponse:&resp error:NULL];
    if (status && [resp respondsToSelector:@selector(statusCode)]) *status = [(NSHTTPURLResponse *)resp statusCode];
    return d;
}
