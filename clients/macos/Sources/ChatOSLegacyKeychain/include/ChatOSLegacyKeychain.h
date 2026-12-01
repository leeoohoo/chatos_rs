#ifndef CHATOS_LEGACY_KEYCHAIN_H
#define CHATOS_LEGACY_KEYCHAIN_H

#include <Security/Security.h>

OSStatus chatos_sec_keychain_copy_default(
    SecKeychainRef * __nonnull CF_RETURNS_RETAINED keychain
);
OSStatus chatos_sec_keychain_get_status(
    SecKeychainRef __nullable keychain,
    SecKeychainStatus * __nonnull status
);
OSStatus chatos_sec_trusted_application_create_from_path(
    const char * __nullable path,
    SecTrustedApplicationRef * __nonnull CF_RETURNS_RETAINED application
);
OSStatus chatos_sec_access_create(
    CFStringRef __nonnull descriptor,
    CFArrayRef __nullable trusted_list,
    SecAccessRef * __nonnull CF_RETURNS_RETAINED access
);
OSStatus chatos_sec_keychain_item_create_from_content(
    SecItemClass item_class,
    SecKeychainAttributeList * __nonnull attributes,
    UInt32 data_length,
    const void * __nullable data,
    SecKeychainRef __nullable keychain,
    SecAccessRef __nullable access,
    SecKeychainItemRef * __nullable CF_RETURNS_RETAINED item
);
OSStatus chatos_sec_keychain_create(
    const char * __nonnull path,
    UInt32 password_length,
    const void * __nullable password,
    Boolean prompt_user,
    SecAccessRef __nullable initial_access,
    SecKeychainRef * __nonnull CF_RETURNS_RETAINED keychain
);
OSStatus chatos_sec_keychain_delete(SecKeychainRef __nullable keychain);
OSStatus chatos_sec_keychain_item_copy_access(
    SecKeychainItemRef __nonnull item,
    SecAccessRef * __nonnull CF_RETURNS_RETAINED access
);
OSStatus chatos_sec_access_copy_acl_list(
    SecAccessRef __nonnull access,
    CFArrayRef * __nonnull CF_RETURNS_RETAINED acl_list
);
CFArrayRef CF_RETURNS_RETAINED __nonnull chatos_sec_acl_copy_authorizations(
    SecACLRef __nonnull acl
);

#endif
