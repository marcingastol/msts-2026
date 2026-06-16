using namespace System.Net

param($Request, $TriggerMetadata)

Write-Host "=== Function started ==="
Write-Host "HTTP method : $($Request.Method)"
Write-Host "Request URL : $($Request.Url)"

# { "id": "doc1", "name": "Demo", "value": 42, "msts": "b-envvar" }

# Cosmos DB connection settings from application settings
Write-Host "--- Reading app settings ---"
$cosmosEndpoint = "https://cosmos-26.documents.azure.com"   # e.g. https://<account>.documents.azure.com
$cosmosKey      = "PNWG19t4Iz8wqASjiVw5Xkvl5rbNpR1nC632VqUyZV5xGyR6cWfPbsUNEPw0NTDX8Qr4oKPPDzdOACDbQ4R4rQ=="        # primary or secondary master key (Base64)
$database       = "msts-db"              # database name
$container      = "msts-container"             # container / collection name
$pkProperty     = "msts" # property name used as partition key, e.g. 'id'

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
