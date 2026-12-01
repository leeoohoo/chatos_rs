#include "ChatOSLegacyKeychain.h"

// These compatibility calls preserve trusted-application ACLs for locally
// re-signed builds. Keep deprecation suppression isolated to this shim.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

OSStatus chatos_sec_keychain_copy_default(SecKeychainRef *keychain) {
    return SecKeychainCopyDefault(keychain);
}

OSStatus chatos_sec_keychain_get_status(
    SecKeychainRef keychain,
    SecKeychainStatus *status
) {
    return SecKeychainGetStatus(keychain, status);
}

OSStatus chatos_sec_trusted_application_create_from_path(
    const char *path,
    SecTrustedApplicationRef *application
) {
    return SecTrustedApplicationCreateFromPath(path, application);
}

OSStatus chatos_sec_access_create(
    CFStringRef descriptor,
    CFArrayRef trusted_list,
    SecAccessRef *access
) {
    return SecAccessCreate(descriptor, trusted_list, access);
}

OSStatus chatos_sec_keychain_item_create_from_content(
    SecItemClass item_class,
    SecKeychainAttributeList *attributes,
    UInt32 data_length,
    const void *data,
    SecKeychainRef keychain,
    SecAccessRef access,
    SecKeychainItemRef *item
) {
    return SecKeychainItemCreateFromContent(
        item_class,
        attributes,
        data_length,
        data,
        keychain,
        access,
        item
    );
}

OSStatus chatos_sec_keychain_create(
    const char *path,
    UInt32 password_length,
    const void *password,
    Boolean prompt_user,
    SecAccessRef initial_access,
    SecKeychainRef *keychain
) {
    return SecKeychainCreate(
        path,
        password_length,
        password,
        prompt_user,
        initial_access,
        keychain
    );
}

OSStatus chatos_sec_keychain_delete(SecKeychainRef keychain) {
    return SecKeychainDelete(keychain);
}

OSStatus chatos_sec_keychain_item_copy_access(
    SecKeychainItemRef item,
    SecAccessRef *access
) {
    return SecKeychainItemCopyAccess(item, access);
}

OSStatus chatos_sec_access_copy_acl_list(
    SecAccessRef access,
    CFArrayRef *acl_list
) {
    return SecAccessCopyACLList(access, acl_list);
}

CFArrayRef chatos_sec_acl_copy_authorizations(SecACLRef acl) {
    return SecACLCopyAuthorizations(acl);
}

#pragma clang diagnostic pop
