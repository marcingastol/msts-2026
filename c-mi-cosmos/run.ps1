using namespace System.Net

param($Request, $TriggerMetadata)

Write-Host "=== Function started (Managed Identity) ==="
Write-Host "HTTP method : $($Request.Method)"
Write-Host "Request URL : $($Request.Url)"

# { "id": "doc1", "name": "Demo", "value": 42, "msts": "c-mi" }

# Cosmos DB connection settings from application settings (no key needed)
Write-Host "--- Reading app settings ---"
$cosmosEndpoint = $env:COSMOS_ENDPOINT
$database       = $env:COSMOS_DATABASE
$container      = $env:COSMOS_CONTAINER
$pkProperty     = $env:COSMOS_PARTITION_KEY_PROPERTY

Write-Host "Cosmos endpoint  : $cosmosEndpoint"
Write-Host "Database         : $database"
Write-Host "Container        : $container"
Write-Host "PK property      : $pkProperty"

# ---- Obtain access token via Managed Identity (IDENTITY_ENDPOINT) ----
Write-Host "--- Acquiring Managed Identity token ---"
$identityEndpoint = $env:IDENTITY_ENDPOINT
$identityHeader   = $env:IDENTITY_HEADER

if (-not $identityEndpoint) {
    Write-Host "ERROR: IDENTITY_ENDPOINT not set. Is Managed Identity enabled on this Function App?"
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::InternalServerError
        Body       = 'Managed Identity not available. Enable system-assigned identity on the Function App.'
    })
    return
}

$tokenUrl = "$($identityEndpoint)?api-version=2019-08-01&resource=https://cosmos.azure.com/"
Write-Host "Token URL: $tokenUrl"

try {
    $tokenResponse = Invoke-RestMethod -Uri $tokenUrl -Method Get -ErrorAction Stop `
        -Headers @{ 'X-IDENTITY-HEADER' = $identityHeader }
    $accessToken = $tokenResponse.access_token
    Write-Host "Token acquired (first 20 chars): $($accessToken.Substring(0, 20))..."
}
catch {
    Write-Host "ERROR acquiring token: $($_.Exception.Message)"
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::InternalServerError
        Body       = "Failed to acquire Managed Identity token: $($_.Exception.Message)"
    })
    return
}

# ---- Parse and validate request body ----
Write-Host "--- Parsing request body ---"
$document = $Request.Body
Write-Host "Document received: $($document | ConvertTo-Json -Depth 5 -Compress)"

if (-not $document) {
    Write-Host "ERROR: Missing request body — returning 400."
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::BadRequest
        Body       = 'Request body must be a JSON object.'
    })
    return
}

# Generate a random GUID for 'id' if not supplied
if (-not $document.id) {
    $generatedId = [System.Guid]::NewGuid().ToString()
    $document | Add-Member -NotePropertyName 'id' -NotePropertyValue $generatedId -Force
    Write-Host "Generated new id: $generatedId"
}

Write-Host "Document id: $($document.id)"

# Extract partition key value from the document
$pkValue = $document.$pkProperty
Write-Host "Partition key value ($pkProperty): $pkValue"
if ($null -eq $pkValue) {
    Write-Host "ERROR: Partition key property '$pkProperty' not found in document — returning 400."
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::BadRequest
        Body       = "Document must contain the partition key property: '$pkProperty'."
    })
    return
}

# ---- Build request headers (Bearer token — no HMAC signing needed) ----
Write-Host "--- Building request headers ---"
$xDate    = [DateTime]::UtcNow.ToString('r', [System.Globalization.CultureInfo]::InvariantCulture)
$pkHeader = "[`"$pkValue`"]"

Write-Host "Date header                  : $xDate"
Write-Host "x-ms-documentdb-partitionkey : $pkHeader"

$headers = @{
    'Authorization'                  = "Bearer $accessToken"
    'x-ms-version'                   = '2018-12-31'
    'x-ms-date'                      = $xDate
    'Accept'                         = 'application/json'
    'x-ms-documentdb-partitionkey'   = $pkHeader
}

$resourceLink = "dbs/$database/colls/$container"
$url = "$cosmosEndpoint/$resourceLink/docs"
Write-Host "Target URL: $url"

# ---- Call Cosmos DB REST API ----
Write-Host "--- Calling Cosmos DB REST API ---"
try {
    $bodyJson = $document | ConvertTo-Json -Depth 10
    Write-Host "Request body JSON: $bodyJson"

    $response = Invoke-RestMethod -Uri $url -Method Post -Headers $headers `
                    -ContentType "application/json" -Body $bodyJson -ErrorAction Stop

    Write-Host "=== Document inserted successfully. id: $($response.id) ==="

    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::Created
        Body       = ($response | ConvertTo-Json -Depth 10)
    })
}
catch {
    $statusCode = [int]$_.Exception.Response.StatusCode
    $errorBody  = $_.ErrorDetails.Message
    Write-Host "=== ERROR: Cosmos DB call failed ==="
    Write-Host "HTTP status : $statusCode"
    Write-Host "Error body  : $errorBody"
    Write-Host "Exception   : $($_.Exception.Message)"

    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = if ($statusCode) { $statusCode } else { 500 }
        Body       = $errorBody
    })
}

Write-Host "=== Function finished ==="

Write-Host "Cosmos endpoint  : $cosmosEndpoint"
Write-Host "Database         : $database"
Write-Host "Container        : $container"
Write-Host "PK property      : $pkProperty"
Write-Host "Key present      : $(-not [string]::IsNullOrEmpty($cosmosKey))"

# The document to insert comes from the request body.
# The body must be a JSON object. 'id' is required by Cosmos DB.
Write-Host "--- Parsing request body ---"
$document = $Request.Body
Write-Host "Document received: $($document | ConvertTo-Json -Depth 5 -Compress)"

if (-not $document -or -not $document.id) {
    Write-Host "ERROR: Missing document or 'id' property — returning 400."
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::BadRequest
        Body       = 'Request body must be a JSON object with at least an "id" property.'
    })
    return
}

Write-Host "Document id: $($document.id)"

# Extract partition key value from the document
$pkValue = $document.$pkProperty
Write-Host "Partition key value ($pkProperty): $pkValue"
if ($null -eq $pkValue) {
    Write-Host "ERROR: Partition key property '$pkProperty' not found in document — returning 400."
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::BadRequest
        Body       = "Document must contain the partition key property: '$pkProperty'."
    })
    return
}

# ---- Build Cosmos DB REST API authorization header (master key) ----
# Reference: https://learn.microsoft.com/rest/api/cosmos-db/access-control-on-cosmosdb-resources
Write-Host "--- Building authorization header ---"
Add-Type -AssemblyName System.Web

$verb         = 'POST'
$resourceType = 'docs'
$resourceLink = "dbs/$database/colls/$container"
$xDate        = [DateTime]::UtcNow.ToString('r', [System.Globalization.CultureInfo]::InvariantCulture)

Write-Host "Verb          : $verb"
Write-Host "Resource type : $resourceType"
Write-Host "Resource link : $resourceLink"
Write-Host "Date header   : $xDate"

$sigCleartext = @($verb.ToLower() + "`n" + $resourceType.ToLower() + "`n" + $resourceLink + "`n" + $xDate.ToLower() + "`n" + "" + "`n")
Write-Host "sigCleartext  : $sigCleartext"

$keyBytes    = [System.Convert]::FromBase64String($cosmosKey)
$hmacsha     = New-Object -TypeName System.Security.Cryptography.HMACSHA256 -ArgumentList (, $keyBytes)
$hash        = $hmacsha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sigCleartext))
$signature   = [System.Convert]::ToBase64String($hash)
$authorization = [System.Web.HttpUtility]::UrlEncode("type=master&ver=1.0&sig=$signature")

Write-Host "Signature computed (first 20 chars): $($signature.Substring(0, [Math]::Min(20, $signature.Length)))..."

# Cosmos DB expects the partition key as a JSON array, e.g. ["doc1"]
$pkHeader = "[`"$pkValue`"]"
Write-Host "x-ms-documentdb-partitionkey header: $pkHeader"

$headers = @{
    'authorization'                  = $authorization
    'x-ms-version'                   = '2018-12-31'
    'Cache-Control'                  = 'no-cache'
    'x-ms-date'                      = $xDate
    'Accept'                         = 'application/json'
    'User-Agent'                     = 'PowerShell-RestApi-Samples'
    'x-ms-documentdb-partitionkey'   = $pkHeader
}

$url = "$cosmosEndpoint/$resourceLink/docs"
Write-Host "Target URL: $url"

Write-Host "--- Calling Cosmos DB REST API ---"
try {
    $bodyJson = $document | ConvertTo-Json -Depth 10
    Write-Host "Request body JSON: $bodyJson"

    $response = Invoke-RestMethod -Uri $url -Method Post -Headers $headers `
                    -ContentType "application/json" -Body $bodyJson -ErrorAction Stop

    Write-Host "=== Document inserted successfully. id: $($response.id) ==="

    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = [HttpStatusCode]::Created
        Body       = ($response | ConvertTo-Json -Depth 10)
    })
}
catch {
    $statusCode = [int]$_.Exception.Response.StatusCode
    $errorBody  = $_.ErrorDetails.Message
    Write-Host "=== ERROR: Cosmos DB call failed ==="
    Write-Host "HTTP status : $statusCode"
    Write-Host "Error body  : $errorBody"
    Write-Host "Exception   : $($_.Exception.Message)"

    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = if ($statusCode) { $statusCode } else { 500 }
        Body       = $errorBody
    })
}

Write-Host "=== Function finished ==="
