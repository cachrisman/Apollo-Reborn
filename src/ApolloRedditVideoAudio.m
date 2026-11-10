#import "ApolloRedditVideoAudio.h"

NSString *_Nullable ApolloRedditVideoAssetID(NSURL *_Nullable url) {
    NSString *host = url.host.lowercaseString;
    if (![host isEqualToString:@"v.redd.it"] && ![host isEqualToString:@"packaged-media.redd.it"]) return nil;
    for (NSString *component in url.pathComponents) {
        if ([component isEqualToString:@"/"]) continue;
        // Only the first real component counts; it must be plain alphanumerics.
        NSRange bad = [component rangeOfString:@"^[A-Za-z0-9]+$" options:NSRegularExpressionSearch];
        return bad.location == NSNotFound ? nil : component;
    }
    return nil;
}

NSURL *ApolloRedditVideoManifestURL(NSString *assetID) {
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://v.redd.it/%@/DASHPlaylist.mpd", assetID]];
}

// Strips an XML namespace prefix ("ns:Representation" -> "Representation").
static NSString *ARVLocalName(NSString *name) {
    NSRange colon = [name rangeOfString:@":" options:NSBackwardsSearch];
    return colon.location == NSNotFound ? name : [name substringFromIndex:colon.location + 1];
}

@interface ApolloRedditVideoMPDParser : NSObject <NSXMLParserDelegate>
@property (nonatomic, copy, nullable) NSString *bestBase;
@end

@implementation ApolloRedditVideoMPDParser {
    BOOL _setIsAudio;
    BOOL _inRepresentation;
    BOOL _repIsAudio;
    BOOL _inBaseURL;
    NSInteger _repBandwidth;
    NSMutableString *_baseText;
    NSString *_repBase;
    NSInteger _bestBandwidth;
}

- (instancetype)init {
    if ((self = [super init])) {
        _bestBandwidth = NSIntegerMax;
    }
    return self;
}

- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName attributes:(NSDictionary<NSString *, NSString *> *)attributeDict {
    NSString *name = ARVLocalName(elementName);
    if ([name isEqualToString:@"AdaptationSet"]) {
        _setIsAudio = [attributeDict[@"contentType"] isEqualToString:@"audio"] ||
                      [attributeDict[@"mimeType"] hasPrefix:@"audio/"];
    } else if ([name isEqualToString:@"Representation"]) {
        _inRepresentation = YES;
        _repIsAudio = _setIsAudio || [attributeDict[@"mimeType"] hasPrefix:@"audio/"];
        NSString *bw = attributeDict[@"bandwidth"];
        _repBandwidth = bw.length ? bw.integerValue : NSIntegerMax;
        _repBase = nil;
    } else if ([name isEqualToString:@"BaseURL"] && _inRepresentation) {
        // Multiple BaseURLs are alternatives; only the first non-empty one is used.
        _inBaseURL = YES;
        _baseText = [NSMutableString string];
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    if (_inBaseURL) [_baseText appendString:string];
}

- (void)parser:(NSXMLParser *)parser foundCDATA:(NSData *)CDATABlock {
    if (!_inBaseURL) return;
    NSString *text = [[NSString alloc] initWithData:CDATABlock encoding:NSUTF8StringEncoding];
    if (text) [_baseText appendString:text];
}

- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)elementName namespaceURI:(NSString *)namespaceURI qualifiedName:(NSString *)qName {
    NSString *name = ARVLocalName(elementName);
    if ([name isEqualToString:@"BaseURL"]) {
        _inBaseURL = NO;
        NSString *trimmed = [_baseText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!_repBase && trimmed.length) _repBase = trimmed;
        _baseText = nil;
    } else if ([name isEqualToString:@"Representation"]) {
        NSString *base = _repBase;
        if (_repIsAudio && base.length && (!_bestBase || _repBandwidth < _bestBandwidth)) {
            _bestBase = base;
            _bestBandwidth = _repBandwidth;
        }
        _inRepresentation = NO;
        _repIsAudio = NO;
        _repBase = nil;
    } else if ([name isEqualToString:@"AdaptationSet"]) {
        _setIsAudio = NO;
    }
}

@end

NSURL *_Nullable ApolloRedditVideoLowestAudioURL(NSData *manifestData, NSURL *manifestURL) {
    if (manifestData.length == 0 || !manifestURL) return nil;
    NSXMLParser *xml = [[NSXMLParser alloc] initWithData:manifestData];
    xml.shouldProcessNamespaces = NO;
    ApolloRedditVideoMPDParser *delegate = [ApolloRedditVideoMPDParser new];
    xml.delegate = delegate;
    if (![xml parse] || xml.parserError || !delegate.bestBase) return nil;
    NSURL *resolved = [NSURL URLWithString:delegate.bestBase relativeToURL:manifestURL].absoluteURL;
    if (![resolved.scheme.lowercaseString isEqualToString:@"https"]) return nil;
    if (![resolved.host.lowercaseString isEqualToString:@"v.redd.it"]) return nil;
    return resolved;
}
