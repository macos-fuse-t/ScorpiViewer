#import "DaemonRequest.h"
#include <curl/curl.h>

static const NSUInteger MaximumResponse = 1 << 20;

static size_t collectResponse(char *ptr, size_t size, size_t count, void *context) {
    NSMutableData *data = (__bridge NSMutableData *)context;
    size_t bytes = size * count;
    if (bytes > MaximumResponse - data.length) return 0;
    [data appendBytes:ptr length:bytes];
    return bytes;
}

static NSDictionary *dictionary(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

NSString *ScorpiDaemonVMPath(NSString *vmID, NSString *rest) {
    NSCharacterSet *safe = [NSCharacterSet characterSetWithCharactersInString:
                            @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-."];
    return [NSString stringWithFormat:@"/v1/vms/%@%@",
            [vmID stringByAddingPercentEncodingWithAllowedCharacters:safe], rest ?: @""];
}

NSDictionary *ScorpiDaemonRequest(NSString *socket, NSString *method, NSString *path,
                                  NSDictionary *body, NSTimeInterval timeout, NSError **error) {
    NSMutableData *response = [NSMutableData data];
    NSData *json = body ? [NSJSONSerialization dataWithJSONObject:body options:0 error:nil] : nil;
    NSString *message = nil;
    long status = 0;
    CURL *curl = curl_easy_init();
    if (!curl) return nil;
    struct curl_slist *headers = json ? curl_slist_append(NULL, "Content-Type: application/json") : NULL;
    curl_easy_setopt(curl, CURLOPT_URL, [@"http://localhost" stringByAppendingString:path].UTF8String);
    curl_easy_setopt(curl, CURLOPT_UNIX_SOCKET_PATH, socket.fileSystemRepresentation);
    curl_easy_setopt(curl, CURLOPT_PROXY, "");
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, (long)(timeout * 1000));
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, collectResponse);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, (__bridge void *)response);
    if (json) {
        curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, (long)json.length);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, json.bytes);
    }
    curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, method.UTF8String);
    CURLcode result = curl_easy_perform(curl);
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_cleanup(curl);
    curl_slist_free_all(headers);

    if (result != CURLE_OK) {
        message = [NSString stringWithFormat:@"Scorpi does not answer: %s", curl_easy_strerror(result)];
    } else {
        NSDictionary *envelope = response.length ?
            dictionary([NSJSONSerialization JSONObjectWithData:response options:0 error:nil]) : nil;
        if (status >= 200 && status < 300)
            return dictionary(envelope[@"data"]) ?: @{};
        id text = dictionary(envelope[@"error"])[@"message"];
        message = [text isKindOfClass:NSString.class] ? text :
            [NSString stringWithFormat:@"Scorpi answered with status %ld", status];
    }
    if (error)
        *error = [NSError errorWithDomain:@"ScorpiDaemon" code:status
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    return nil;
}
