#pragma once
#include <Security/Security.h>

// Existing pairings use the file-based login keychain (Apple TN3137).
// LAContext alone does not control its legacy ACL prompts. Keep the exception
// local to these two calls until support for those items can be retired.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static inline OSStatus PerchGetLoginInteraction(Boolean *allowed) {
    return SecKeychainGetUserInteractionAllowed(allowed);
}
static inline OSStatus PerchSetLoginInteraction(Boolean allowed) {
    return SecKeychainSetUserInteractionAllowed(allowed);
}
#pragma clang diagnostic pop
