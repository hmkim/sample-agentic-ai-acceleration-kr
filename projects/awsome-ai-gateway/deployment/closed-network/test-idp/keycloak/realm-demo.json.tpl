{
  "realm": "demo",
  "displayName": "Demo (Entra ID stand-in)",
  "enabled": true,
  "sslRequired": "external",
  "registrationAllowed": false,
  "loginWithEmailAllowed": true,
  "duplicateEmailsAllowed": false,
  "resetPasswordAllowed": false,
  "rememberMe": false,
  "bruteForceProtected": true,
  "permanentLockout": false,
  "failureFactor": 10,
  "accessTokenLifespan": 3600,
  "accessTokenLifespanForImplicitFlow": 900,
  "ssoSessionIdleTimeout": 1800,
  "ssoSessionMaxLifespan": 36000,
  "offlineSessionIdleTimeout": 2592000,
  "accessCodeLifespan": 60,
  "accessCodeLifespanUserAction": 300,
  "accessCodeLifespanLogin": 1800,
  "defaultSignatureAlgorithm": "RS256",
  "otpPolicyType": "totp",
  "otpPolicyAlgorithm": "HmacSHA1",
  "otpPolicyDigits": 6,
  "otpPolicyPeriod": 30,
  "otpPolicyLookAheadWindow": 1,
  "requiredActions": [
    { "alias": "CONFIGURE_TOTP", "name": "Configure OTP", "providerId": "CONFIGURE_TOTP", "enabled": true, "defaultAction": true, "priority": 10, "config": {} },
    { "alias": "UPDATE_PASSWORD", "name": "Update Password", "providerId": "UPDATE_PASSWORD", "enabled": true, "defaultAction": false, "priority": 30, "config": {} },
    { "alias": "VERIFY_EMAIL", "name": "Verify Email", "providerId": "VERIFY_EMAIL", "enabled": false, "defaultAction": false, "priority": 50, "config": {} },
    { "alias": "UPDATE_PROFILE", "name": "Update Profile", "providerId": "UPDATE_PROFILE", "enabled": false, "defaultAction": false, "priority": 40, "config": {} },
    { "alias": "TERMS_AND_CONDITIONS", "name": "Terms and Conditions", "providerId": "TERMS_AND_CONDITIONS", "enabled": false, "defaultAction": false, "priority": 20, "config": {} }
  ],
  "roles": {
    "client": {
      "awsome-ai-gateway": [
        { "name": "ClaudeAdmin", "description": "admin-ui administrators (= Entra app role ClaudeAdmin)" },
        { "name": "Claude_Dev", "description": "team Dev (= Entra app role Claude_Dev)" },
        { "name": "Claude_AI_Omics", "description": "team AI_Omics (department auto-creation path)" },
        { "name": "Claude_Platform", "description": "spare team role" }
      ]
    }
  },
  "groups": [
    { "name": "Claude_Dev", "path": "/Claude_Dev", "clientRoles": { "awsome-ai-gateway": [ "Claude_Dev" ] } }
  ],
  "users": [
    {
      "username": "admin1@example.com", "email": "admin1@example.com", "emailVerified": true, "enabled": true,
      "firstName": "Admin", "lastName": "One",
      "clientRoles": { "awsome-ai-gateway": [ "ClaudeAdmin", "Claude_Dev" ] },
      "realmRoles": [ "default-roles-demo", "offline_access" ],
      "credentials": [
        { "type": "password", "value": "{{ .pw_admin1 }}", "temporary": false },
        { "type": "otp", "userLabel": "test-totp", "secretData": "{\"value\":\"{{ .otp_admin1 }}\"}", "credentialData": "{\"subType\":\"totp\",\"digits\":6,\"counter\":0,\"period\":30,\"algorithm\":\"HmacSHA1\"}" }
      ]
    },
    {
      "username": "dev1@example.com", "email": "dev1@example.com", "emailVerified": true, "enabled": true,
      "firstName": "Dev", "lastName": "One",
      "groups": [ "/Claude_Dev" ],
      "realmRoles": [ "default-roles-demo", "offline_access" ],
      "credentials": [
        { "type": "password", "value": "{{ .pw_dev1 }}", "temporary": false },
        { "type": "otp", "userLabel": "test-totp", "secretData": "{\"value\":\"{{ .otp_dev1 }}\"}", "credentialData": "{\"subType\":\"totp\",\"digits\":6,\"counter\":0,\"period\":30,\"algorithm\":\"HmacSHA1\"}" }
      ]
    },
    {
      "username": "omics1@example.com", "email": "omics1@example.com", "emailVerified": true, "enabled": true,
      "firstName": "Omics", "lastName": "One",
      "clientRoles": { "awsome-ai-gateway": [ "Claude_AI_Omics" ] },
      "realmRoles": [ "default-roles-demo", "offline_access" ],
      "credentials": [
        { "type": "password", "value": "{{ .pw_omics1 }}", "temporary": false },
        { "type": "otp", "userLabel": "test-totp", "secretData": "{\"value\":\"{{ .otp_omics1 }}\"}", "credentialData": "{\"subType\":\"totp\",\"digits\":6,\"counter\":0,\"period\":30,\"algorithm\":\"HmacSHA1\"}" }
      ]
    },
    {
      "username": "norole1@example.com", "email": "norole1@example.com", "emailVerified": true, "enabled": true,
      "firstName": "NoRole", "lastName": "One",
      "realmRoles": [ "default-roles-demo", "offline_access" ],
      "credentials": [
        { "type": "password", "value": "{{ .pw_norole1 }}", "temporary": false },
        { "type": "otp", "userLabel": "test-totp", "secretData": "{\"value\":\"{{ .otp_norole1 }}\"}", "credentialData": "{\"subType\":\"totp\",\"digits\":6,\"counter\":0,\"period\":30,\"algorithm\":\"HmacSHA1\"}" }
      ]
    },
    {
      "username": "noemail1", "enabled": true,
      "firstName": "NoEmail", "lastName": "One",
      "clientRoles": { "awsome-ai-gateway": [ "Claude_Dev" ] },
      "realmRoles": [ "default-roles-demo", "offline_access" ],
      "credentials": [
        { "type": "password", "value": "{{ .pw_noemail1 }}", "temporary": false },
        { "type": "otp", "userLabel": "test-totp", "secretData": "{\"value\":\"{{ .otp_noemail1 }}\"}", "credentialData": "{\"subType\":\"totp\",\"digits\":6,\"counter\":0,\"period\":30,\"algorithm\":\"HmacSHA1\"}" }
      ]
    }
  ],
  "clients": [
    {
      "clientId": "awsome-ai-gateway",
      "name": "AWSome AI Gateway (= Entra app registration, single OIDC_AUDIENCE)",
      "enabled": true,
      "protocol": "openid-connect",
      "publicClient": true,
      "standardFlowEnabled": true,
      "implicitFlowEnabled": false,
      "directAccessGrantsEnabled": false,
      "serviceAccountsEnabled": false,
      "consentRequired": false,
      "frontchannelLogout": true,
      "fullScopeAllowed": true,
      "rootUrl": "https://admin.example.com",
      "redirectUris": [
        "http://localhost:8090/callback",
        "https://admin.example.com/api/auth/callback"
      ],
      "webOrigins": [ "https://admin.example.com" ],
      "attributes": {
        "pkce.code.challenge.method": "S256",
        "use.refresh.tokens": "true",
        "post.logout.redirect.uris": "https://admin.example.com/*##http://localhost:8090/*",
        "oauth2.device.authorization.grant.enabled": "false",
        "oidc.ciba.grant.enabled": "false"
      },
      "defaultClientScopes": [ "web-origins", "acr", "profile", "email", "basic" ],
      "optionalClientScopes": [ "offline_access" ],
      "protocolMappers": [
        {
          "name": "app-roles (Entra roles claim)",
          "protocol": "openid-connect",
          "protocolMapper": "oidc-usermodel-client-role-mapper",
          "consentRequired": false,
          "config": {
            "usermodel.clientRoleMapping.clientId": "awsome-ai-gateway",
            "claim.name": "roles",
            "multivalued": "true",
            "jsonType.label": "String",
            "id.token.claim": "true",
            "access.token.claim": "true",
            "userinfo.token.claim": "true",
            "lightweight.claim": "false"
          }
        }
      ]
    },
    {
      "clientId": "urn:amazon:webservices:clientvpn",
      "name": "AWS Client VPN (= Entra gallery app)",
      "enabled": true,
      "protocol": "saml",
      "frontchannelLogout": false,
      "fullScopeAllowed": true,
      "redirectUris": [
        "http://127.0.0.1:35001",
        "https://self-service.clientvpn.amazonaws.com/api/auth/sso/saml"
      ],
      "attributes": {
        "saml.assertion.signature": "true",
        "saml.server.signature": "true",
        "saml.client.signature": "false",
        "saml.force.post.binding": "true",
        "saml.authnstatement": "true",
        "saml_name_id_format": "email",
        "saml_force_name_id_format": "true",
        "saml.signature.algorithm": "RSA_SHA256",
        "saml_signature_canonicalization_method": "http://www.w3.org/2001/10/xml-exc-c14n#",
        "saml.encrypt": "false",
        "saml.allow.ecp.flow": "false"
      },
      "protocolMappers": [
        {
          "name": "memberOf (group names; Entra emits group ObjectIDs)",
          "protocol": "saml",
          "protocolMapper": "saml-group-membership-mapper",
          "consentRequired": false,
          "config": { "attribute.name": "memberOf", "full.path": "false", "single": "true", "attribute.nameformat": "Basic" }
        },
        {
          "name": "FirstName",
          "protocol": "saml",
          "protocolMapper": "saml-user-property-mapper",
          "consentRequired": false,
          "config": { "user.attribute": "firstName", "attribute.name": "FirstName", "attribute.nameformat": "Basic" }
        },
        {
          "name": "LastName",
          "protocol": "saml",
          "protocolMapper": "saml-user-property-mapper",
          "consentRequired": false,
          "config": { "user.attribute": "lastName", "attribute.name": "LastName", "attribute.nameformat": "Basic" }
        }
      ]
    }
  ]
}
