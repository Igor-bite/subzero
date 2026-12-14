import Foundation
import NetworkExtension

// The content-filter system extension. The system starts it as root and instantiates the
// provider class named in Info.plist (`NetworkExtension` → `NEProviderClasses`):
// `SubzeroFilter.FilterProvider`.
autoreleasepool {
    NEProvider.startSystemExtensionMode()
}
dispatchMain()
