#ifndef FLOWSEAL_AUTHORIZATION_H
#define FLOWSEAL_AUTHORIZATION_H

#include <stdio.h>
#include <Security/Authorization.h>

OSStatus StartAuthorizedFlowseal(AuthorizationRef authorization, const char *path, const char *uid, FILE **channel);

#endif
