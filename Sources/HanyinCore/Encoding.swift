import Foundation

public extension String {
    /// Encode string as GB18030 / GBK bytes for CPCL `COUNTRY CHINA` text commands.
    /// Uses CFStringEncoding `0x0632` (`kCFStringEncodingGB_18030_2000`), matching the official HPRT SDK's `PTEncode`.
    func gbkData() -> Data {
        let enc = CFStringConvertEncodingToNSStringEncoding(0x0632)
        return (self as NSString).data(using: enc, allowLossyConversion: false) ?? Data()
    }
}
