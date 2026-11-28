function Get-HtmlAttributes([string]$Tag) {
    $result = @{}
    $pattern = '(?:^|\s)(?<name>[\w:-]+)(?:\s*=\s*(?:"(?<value>[^"]*)"|''(?<value>[^'']*)''|(?<value>[^\s>]+)))?'
    foreach ($match in [regex]::Matches($Tag, $pattern)) {
        $result[$match.Groups['name'].Value] = [Net.WebUtility]::HtmlDecode($match.Groups['value'].Value)
    }
    return $result
}

function Test-HiddenOrDisabled($Attributes) {
    return ($Attributes.ContainsKey('disabled') -or $Attributes.ContainsKey('hidden') -or
        $Attributes['aria-disabled'] -ieq 'true' -or $Attributes['aria-hidden'] -ieq 'true' -or
        $Attributes['style'] -match '(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden)\s*(?:!important\s*)?(?:;|$)')
}

function Get-PortalForms([string]$Html) {
    $markup = [regex]::Replace($Html, '(?is)<!--.*?-->|<(script|style)\b[^>]*>.*?</\1\s*>', '')
    foreach ($match in [regex]::Matches($markup, '(?is)<form\b(?<attr>[^>]*)>(?<body>.*?)</form\s*>')) {
        $attrs = Get-HtmlAttributes $match.Groups['attr'].Value
        $fields = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
        $names = [Collections.Generic.List[string]]::new()
        $editable = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
        $hasSubmit = $false
        $blocked = Test-HiddenOrDisabled $attrs
        $password = $false
        $body = $match.Groups['body'].Value
        $fieldset = @([regex]::Matches($body, '(?is)<fieldset\b[^>]*>') |
            Where-Object { Test-HiddenOrDisabled (Get-HtmlAttributes $_.Value) })
        foreach ($tag in [regex]::Matches($body, '(?is)<(?<kind>input|select|textarea|button)\b[^>]*>')) {
            $field = Get-HtmlAttributes $tag.Value
            $kind = $tag.Groups['kind'].Value
            $name = $field['name']
            $type = $field['type']
            if ($name) {
                $names.Add($name)
                if ($type -eq 'password') { $password = $true }
                if ($type -eq 'hidden') { $fields[$name] = [string]$field['value'] }
            }
            if ($blocked -or $fieldset.Count -gt 0 -or (Test-HiddenOrDisabled $field)) { continue }
            if ($type -eq 'submit' -or ($kind -eq 'button' -and -not $type)) { $hasSubmit = $true }
            if ($kind -eq 'input' -and $name -and -not $field.ContainsKey('readonly') -and
                (-not $type -or $type -in @('text', 'password', 'email', 'tel', 'number'))) {
                $editable[$name] = if ($type) { $type } else { 'text' }
            }
        }
        [pscustomobject]@{
            Name = $attrs['name']; Action = [string]$attrs['action']; Method = [string]$attrs['method']
            Hidden = $fields; Names = $names.ToArray(); HasPassword = $password
            Editable = $editable; HasEnabledSubmit = $hasSubmit
        }
    }
}

function Send-PortalGet($Context, $Config, $Portal, [uri]$Uri, $Cookies, [int]$MaxRedirects = 3) {
    $origin = Get-PortalOrigin $Portal
    for ($i = 0; $i -le $MaxRedirects; $i++) {
        if ($Uri.GetLeftPart([UriPartial]::Authority) -ne $origin) { return @{ State = 'ProfileMismatch' } }
        $timeout = if ($Context['QuickPortal']) { 2 } else { $Config.Probe.TimeoutSeconds }
        $response = Send-Web $Context $Uri $timeout -Pin $Portal.Address -Cookies $Cookies
        if ($response.ExitCode -ne 0 -or $response.Status -ge 500 -or $response.Status -eq 429) {
            return @{ State = 'PortalUnavailable' }
        }
        $redirect = Get-RedirectUri $Uri $response
        if ($null -eq $redirect) { return @{ State = 'Received'; Response = $response; Uri = $Uri } }
        $Uri = $redirect
    }
    return @{ State = 'ProfileMismatch' }
}

function Convert-DrComPassword([string]$Password, [string]$PidValue, [string]$Challenge) {
    $value = $PidValue + $Password + $Challenge
    $bytes = [byte[]]::new($value.Length)
    try {
        for ($i = 0; $i -lt $value.Length; $i++) { $bytes[$i] = [byte]([int]$value[$i] -band 255) }
        $md5 = [Security.Cryptography.MD5]::Create()
        try { $hash = [BitConverter]::ToString($md5.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant() }
        finally { $md5.Dispose() }
        return $hash + $Challenge + $PidValue
    }
    finally { [Array]::Clear($bytes, 0, $bytes.Length) }
}

function Get-LoginPlan($Context, $Config, $Portal, [uri]$Redirect) {
    $origin = [uri]$portal.Origin
    if (-not (Confirm-PortalRoute $Context $portal.Address)) { return @{ State = 'RouteUnavailable' } }
    $cookies = [Net.CookieContainer]::new()
    $pageRequest = Test-PathUri $origin $portal.PagePath
    if ((Get-Value $portal 'UseRedirectPage' $false) -eq $true -and $null -ne $Redirect -and
        $Redirect.GetLeftPart([UriPartial]::Authority) -eq $origin.GetLeftPart([UriPartial]::Authority)) {
        $pageRequest = $Redirect
    }
    $page = Send-PortalGet $Context $Config $Portal $pageRequest $cookies
    if ($page.State -ne 'Received') { return @{ State = $page.State } }
    if ($page.Response.Status -ne 200 -or -not $page.Response.Body -or
        -not $page.Response.Body.Contains([string]$portal.PageMarker)) { return @{ State = 'ProfileMismatch' } }

    $formName = [string](Get-Value $portal 'FormName' '')
    $formsOnPage = @(Get-PortalForms $page.Response.Body)
    $forms = @($formsOnPage | Where-Object { -not $formName -or $_.Name -ceq $formName })
    $form = if ($forms.Count -eq 1) { $forms[0] }
    $fields = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    $transform = $null
    if ($portal.Adapter -eq 'DrComLegacy') {
        $visible = @($formsOnPage | Where-Object { $_.Name -ceq 'form1' })
        if ($visible.Count -ne 1 -or -not $visible[0].HasEnabledSubmit -or
            -not $visible[0].Editable.ContainsKey($portal.UsernameField) -or
            $visible[0].Editable[$portal.UsernameField] -eq 'password' -or
            -not $visible[0].Editable.ContainsKey($portal.PasswordField) -or
            $visible[0].Editable[$portal.PasswordField] -ne 'password') { return @{ State = 'LoginClosed' } }

        $visibleMarkup = [regex]::Replace($page.Response.Body, '(?is)<!--.*?-->|<(script|style)\b[^>]*>.*?</\1\s*>|<[^>]+>', '')
        $visibleText = [Net.WebUtility]::HtmlDecode($visibleMarkup)
        if ($visibleText -match '(?:该|此|当前)\s*时段\s*(?:禁用|禁止登录|暂停登录|无法登录|不允许登录)') {
            return @{ State = 'LoginClosed' }
        }
        if ($null -eq $form -or $form.Method -ine 'POST' -or
            -not $form.Hidden.Contains($portal.UsernameField) -or -not $form.Hidden.Contains($portal.PasswordField) -or
            -not $form.Hidden.Contains('R2')) { return @{ State = 'ProfileMismatch' } }
        foreach ($name in $form.Hidden.Keys) { $fields[$name] = $form.Hidden[$name] }
        $scriptUri = Test-PathUri $origin $portal.ScriptPath
        $seen = @([regex]::Matches($page.Response.Body, '(?is)<script\b[^>]*>') | ForEach-Object {
            $attr = Get-HtmlAttributes $_.Value
            if ($attr['src']) {
                try { ([uri]::new($page.Uri, $attr['src'])).AbsoluteUri } catch { }
            }
        })
        if ($scriptUri.AbsoluteUri -cnotin $seen) { return @{ State = 'ProfileMismatch' } }
        $scriptPage = Send-PortalGet $Context $Config $Portal $scriptUri $cookies
        if ($scriptPage.State -ne 'Received') { return @{ State = $scriptPage.State } }
        $code = $scriptPage.Response.Body
        if ($scriptPage.Response.Status -ne 200 -or -not $code -or
            $code -notmatch 'calcMD5\s*\(\s*tmpchar\s*\)\s*\+\s*calg\s*\+\s*pid' -or
            $code -notmatch 'tmpchar\s*=\s*pid\s*\+\s*form1\.upass\.value\s*\+\s*calg') { return @{ State = 'ProfileMismatch' } }
        $mode = [regex]::Match($code, '(?<![\w$.])ps\s*=\s*([01])\s*;')
        $pidMatch = [regex]::Match($code, '(?<![\w$.])pid\s*=\s*["'']([A-Za-z0-9_-]{1,32})["'']\s*;')
        $challenge = [regex]::Match($code, '(?<![\w$.])calg\s*=\s*["'']([A-Za-z0-9_-]{1,64})["'']\s*;')
        if (-not ($mode.Success -and $pidMatch.Success -and $challenge.Success)) { return @{ State = 'ProfileMismatch' } }
        # The desktop page observed on this campus uses the MD5 branch.
        if ($mode.Groups[1].Value -ne '1') { return @{ State = 'ProfileMismatch' } }
        $fields['R2'] = '1'
        $transform = @{ PidValue = $pidMatch.Groups[1].Value; Challenge = $challenge.Groups[1].Value }
    }

    $configuredHidden = Get-Value $portal 'HiddenFields'
    if ($configuredHidden) {
        foreach ($entry in $configuredHidden.PSObject.Properties) {
            $sourceName = [string]$entry.Value
            if ($null -eq $form -or -not $form.Hidden.Contains($sourceName)) { return @{ State = 'ProfileMismatch' } }
            $fields[$entry.Name] = $form.Hidden[$sourceName]
        }
    }
    $configuredQuery = Get-Value $portal 'RedirectQueryFields'
    if ($configuredQuery) {
        Add-Type -AssemblyName System.Web
        $query = $null
        if ($null -ne $Redirect -and
            $Redirect.GetLeftPart([UriPartial]::Authority) -eq $origin.GetLeftPart([UriPartial]::Authority)) {
            $query = [Web.HttpUtility]::ParseQueryString($Redirect.Query)
        }
        foreach ($entry in $configuredQuery.PSObject.Properties) {
            if ($null -eq $query) { return @{ State = 'ProfileMismatch' } }
            $values = $query.GetValues([string]$entry.Value)
            if ($null -eq $values -or $values.Length -ne 1) { return @{ State = 'ProfileMismatch' } }
            $fields[$entry.Name] = $values[0]
        }
    }
    $constants = Get-Value $portal 'Fields'
    if ($constants) {
        foreach ($entry in $constants.PSObject.Properties) { $fields[$entry.Name] = [string]$entry.Value }
    }
    $loginPath = [string](Get-Value $portal 'LoginPath' '')
    try {
        if ($loginPath) { $target = Test-PathUri $origin $loginPath }
        elseif ($null -ne $form) { $target = Get-WebUri ([uri]::new($page.Uri, $form.Action).AbsoluteUri) }
        else { return @{ State = 'ProfileMismatch' } }
    }
    catch { return @{ State = 'ProfileMismatch' } }
    if ($target.GetLeftPart([UriPartial]::Authority) -ne $origin.GetLeftPart([UriPartial]::Authority)) {
        return @{ State = 'ProfileMismatch' }
    }
    return @{ State = 'Prepared'; Portal = $Portal; Target = $target; Fields = $fields; Transform = $transform; Cookies = $cookies }
}

function ConvertTo-FormData($Fields) {
    $pairs = foreach ($key in $Fields.Keys) {
        [uri]::EscapeDataString([string]$key) + '=' + [uri]::EscapeDataString([string]$Fields[$key])
    }
    return ($pairs -join '&')
}

function Unprotect-Credential($Saved, [bool]$MachineScope = $false) {
    $account = [HfutCampus.Credentials]::Unprotect($Saved.Account, $MachineScope)
    $password = $null
    try {
        $password = [HfutCampus.Credentials]::Unprotect($Saved.Password, $MachineScope)
        $unwrappedAccount = [Net.NetworkCredential]::new('', $account).Password
        return [Management.Automation.PSCredential]::new($unwrappedAccount, $password.Copy())
    }
    finally {
        $account.Dispose()
        if ($null -ne $password) { $password.Dispose() }
    }
}

function Submit-Login($Context, $Config, $Plan, $Credential) {
    $portal = $Plan.Portal
    $target = $Plan.Target
    $fields = $Plan.Fields
    $contentType = $null
    $body = $null
    $password = $Credential.GetNetworkCredential().Password
    try {
        $fields[$portal.UsernameField] = $Credential.UserName
        $fields[$portal.PasswordField] = if ($Plan.Transform) {
            Convert-DrComPassword $password $Plan.Transform.PidValue $Plan.Transform.Challenge
        }
        else { $password }

        if ($portal.Encoding -eq 'Json') {
            $body = ConvertTo-Json -Compress -InputObject $fields
            $contentType = 'application/json; charset=UTF-8'
        }
        else {
            $form = ConvertTo-FormData $fields
            if ($portal.Method -eq 'GET') {
                $builder = [UriBuilder]::new($target)
                $existing = $builder.Query.TrimStart('?')
                $builder.Query = if ($existing) { $existing + '&' + $form } else { $form }
                $target = $builder.Uri
            }
            else {
                $body = $form
                $contentType = 'application/x-www-form-urlencoded'
            }
        }
        $response = Send-Web $Context $target $Config.Probe.TimeoutSeconds $portal.Method $body $contentType $portal.Address $Plan.Cookies
    }
    finally {
        $fields.Remove($portal.UsernameField)
        $fields.Remove($portal.PasswordField)
        $password = $body = $form = $null
    }
    if ($response.ExitCode -eq 28) { return 'LoginTimeout' }
    if ($response.ExitCode -ne 0 -or $response.Status -ge 500 -or $response.Status -eq 429) { return 'PortalUnavailable' }
    if ((Get-Value $portal 'FollowLoginRedirects' $false) -eq $true -and $response.Status -in @(301,302,303)) {
        $next = Get-RedirectUri $target $response
        if ($null -ne $next) {
            $follow = Send-PortalGet $Context $Config $Portal $next $Plan.Cookies
            if ($follow.State -eq 'Received') { $response = $follow.Response }
        }
    }
    $rejection = [string](Get-Value $portal 'RejectionMarker' '')
    if ($response.Status -in @(400,401,403) -or ($rejection -and $response.Body -and $response.Body.Contains($rejection))) {
        return 'LoginRejected'
    }
    return 'Submitted'
}
