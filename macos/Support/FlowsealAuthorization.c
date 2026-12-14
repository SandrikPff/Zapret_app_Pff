#include "FlowsealAuthorization.h"

OSStatus StartAuthorizedFlowseal(AuthorizationRef authorization, const char *path, const char *uid, FILE **channel)
{
    char *const arguments[] = {(char *)uid, NULL};
    // The system API provides a private duplex channel to the user-authorized helper.
    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wdeprecated-declarations"
    OSStatus status = AuthorizationExecuteWithPrivileges(authorization, path, kAuthorizationFlagDefaults, arguments, channel);
    #pragma clang diagnostic pop
    return status;
}
