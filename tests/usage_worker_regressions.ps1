# Exercise the shipped process and its real stdin/stdout protocol with no user data.
param([string]$PreviousHelper, [string]$Rule15Helper, [string]$Rule16Helper, [string]$Rule19Helper, [string]$Rule21Helper)
$ErrorActionPreference='Stop'
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('card-worker-'+[guid]::NewGuid())
$dir=New-Item -ItemType Directory -Path "$tmp\home\sessions" -Force
$exe=(Copy-Item "$PSScriptRoot\..\skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe" $tmp -PassThru).FullName
function Invoke-WorkerScan([string]$kind,[bool]$expected,$request=$null,[hashtable]$receipts=$null) {
    if (!$request) { $request=@{kind=$kind;key=$null;source=@{};at=[DateTimeOffset]::UtcNow.UtcTicks} }
    $psi=[Diagnostics.ProcessStartInfo]::new($exe,'--usage-worker')
    $psi.UseShellExecute=$false
    $psi.CreateNoWindow=$true
    $psi.RedirectStandardInput=$true
    $psi.RedirectStandardOutput=$true
    $psi.EnvironmentVariables['CODEX_HOME']="$tmp\home"
    $p=[Diagnostics.Process]::Start($psi)
    try {
        $p.StandardInput.WriteLine(($request|ConvertTo-Json -Depth 6 -Compress))
        if ($receipts -and $receipts.checkpoint) {
            $p.StandardInput.WriteLine($receipts.checkpoint)
            $p.StandardInput.WriteLine($receipts.chains)
            $p.StandardInput.WriteLine($receipts.snapshot)
        } else {
            $p.StandardInput.WriteLine('-')
            $p.StandardInput.WriteLine('-')
        }
        $p.StandardInput.Close()
        $reader=$p.StandardOutput.ReadToEndAsync()
        if (!$p.WaitForExit(15000)) { $p.Kill(); throw 'worker timeout' }
        $lines=$reader.Result -split '\r?\n'
        if ($receipts -and $lines[0] -eq 'previous') { $lines=$lines[1..($lines.Length-1)] }
        $result=$lines[0] | ConvertFrom-Json
        $upload=$kind -eq 'upload'
        $success=if ($upload) { $result.ok } else { $result.complete }
        $proof=if (!$upload) { '^-$' } elseif ($result.snapshot.buckets.Count -eq 0) { '^\+$' } else { '^\+.+$' }
        if ($p.ExitCode -ne 0 -or $lines[1] -notmatch $proof -or $lines[2] -notmatch $proof -or
            $success -ne $expected) { throw "$kind reply invalid: $lines" }
        if ($kind -ne 'ledger-scan' -and $result.ledger -ne [bool]$request.ledger) { throw 'Worker used wrong backend' }
        if ($null -ne $receipts) {
            $receipts.checkpoint=$lines[1]
            $receipts.chains=$lines[2]
            $receipts.snapshot=$codec.Serialize($codec.DeserializeObject($lines[0]).snapshot)
        }
        if ($request.key) { return $codec.DeserializeObject($lines[0]) }
    } finally { $p.Dispose() }
}
function Test-WorkerGapRecovery([string]$tmp) {
    # A sparse first page has no lower bound. Replay late pages through the packaged
    # worker, the v3 envelope and the receiver without a relay or user credentials.
    $null=New-Item -ItemType Directory -Path "$tmp\home\sessions" -Force
    $exe=(Copy-Item -LiteralPath $exe -Destination $tmp -PassThru).FullName
    $origin=[DateTimeOffset]::Parse('2026-12-22T11:00:00Z')
    $cut=$origin.AddMinutes(30)
    $deadline=$origin.AddDays(3).ToUnixTimeSeconds()
    $identity='gap-fixture'
    $gapKey=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@($identity))
    $hash=$gapKey.Replace('+','-').Replace('/','_').TrimEnd('=')
    [IO.File]::WriteAllText("$tmp\home\auth.json",'{"tokens":{"account_id":"gap-fixture","access_token":"fixture"}}')
    $history=New-Item -ItemType Directory -Path "$tmp\account-usage-history\$hash"
    $observations=foreach ($t in @($origin,$cut)) {
        @{at=$t.ToString('o');used=6;reset=$deadline;segment='fixture'} | ConvertTo-Json -Compress
    }
    [IO.File]::WriteAllLines("$history\2026-12-22.jsonl",[string[]]$observations)
    function Write-UsagePage([string]$Page,[int]$Minute,[int]$Total,[int]$Last,[string]$Source='pro',[string]$Stream) {
        $meta=@{timestamp=$origin.ToString('o');type='session_meta';payload=@{
            id='same-thread';session_id='same-session';creator_account_id=$identity;account_scoped=$true;model_provider='openai'}}
        if ($Stream) { $meta.payload.id=$Stream; $meta.payload.session_id=$Stream }
        $usage=foreach ($n in @($Total,$Last)) {
            @{input_tokens=$n;cached_input_tokens=0;output_tokens=0;total_tokens=$n}
        }
        $event=@{timestamp=$origin.AddMinutes($Minute).ToString('o');type='event_msg';payload=@{
            type='token_count';info=@{total_token_usage=$usage[0];last_token_usage=$usage[1]}
            rate_limits=@{limit_id='codex';plan_type='pro';secondary=@{used_percent=6;window_minutes=10080;resets_at=$deadline}}}}
        if ($Source -ne 'pro') {
            $meta.payload=@{id=$Source;session_id=$Source;model_provider='openai'}
            if ($Source -eq 'api') { $event.payload.rate_limits.plan_type='api' }
            else { $meta.payload.model_provider='third'; $event.payload.rate_limits=$null }
        }
        if ($Last -lt 0) { $event.payload.info.Remove('last_token_usage') }
        if ($Total -lt 0) { $event.payload.info=@{} }
        [IO.File]::WriteAllLines("$tmp\home\sessions\$Page.jsonl",[string[]]@(
            ($meta | ConvertTo-Json -Compress -Depth 5),($event | ConvertTo-Json -Compress -Depth 5)))
    }
    function Receive-UsageSnapshot($snap) {
        $snap['format']='codex-bar-sync'; $snap['v']=3; $snap['accountHash']=$hash
        $snap['memberId']='M'; $snap['nickname']='Fixture'; $snap['bucketSeconds']=300; $snap['retentionDays']=90
        $wireKey=[byte[]](0..31)
        $wire=$sync.GetMethod('UploadBody',$flags).Invoke($null,@($snap,$cut.ToUnixTimeSeconds(),$wireKey,'G','M',$null,$false))
        $peer=$sync.GetMethod('Decrypt',$flags).Invoke($null,@($wire.blob,$wireKey,'G','M',$hash))
        [void]$sync.GetMethod('AttachPaid',$flags).Invoke($null,@($peer,$wire.blob,$wire.paidBlob,$wireKey,'G','M'))
        return $peer
    }
    $request=@{kind='upload';key=$gapKey;at=$cut.UtcTicks;ledger=$true}
    Write-UsagePage tail 16 150 20
    $open=Invoke-WorkerScan upload $true $request
    $prefix=0..135 | ForEach-Object { $origin.AddHours(-11).AddMinutes(5*$_).ToUnixTimeSeconds() }
    $unbounded=Receive-UsageSnapshot $open.snapshot
    if ($unbounded.partialDays.Count -ne 91 -or ($unbounded.gapSlots -join ',') -ne ($prefix -join ',') -or
        !$unbounded.ContainsKey('gapInfo') -or [long]$unbounded.gapInfo.openUntil -ne $origin.AddMinutes(15).ToUnixTimeSeconds()) {
        throw 'Cover all 91 dates through the 11:15 UTC slot with structured openUntil, ending at 11:20'
    }
    $openGaps=$sync.GetMethod('CalibrationGaps',$flags).Invoke($null,@($codec.DeserializeObject('{}')))
    $sync.GetMethod('AddPeerGaps',$flags).Invoke($null,@($unbounded,$openGaps))
    $missing=$sync.GetMethod('MissingUsage',$flags)
    if (!$missing.Invoke($null,@($openGaps,$origin.AddDays(-20).UtcTicks,$origin.AddDays(-20).AddMinutes(4).UtcTicks)) -or
        !$missing.Invoke($null,@($openGaps,$origin.AddMinutes(16).UtcTicks,$origin.AddMinutes(18).UtcTicks)) -or
        $missing.Invoke($null,@($openGaps,$origin.AddMinutes(20).UtcTicks,$cut.UtcTicks))) {
        throw 'The receiving member must keep the unknown prefix but allow later observations'
    }
    Write-UsagePage earlier 8 100 100
    # An independent API-only prefix must neither hide a real subscription gap
    # nor veto unrelated samples on the receiving member.
    Write-UsagePage api 21 230 30 api
    Write-UsagePage sparseApi 22 250 -1 api
    Write-UsagePage malformedApi 23 -1 -1 api
    Write-UsagePage third 25 300 40 third
    $bounded=Invoke-WorkerScan upload $true $request
    $snap=$bounded.snapshot
    if ($snap.partialDays.Count -ne 1 -or $snap.partialDays[0] -ne '2026-12-22' -or
        ($snap.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum -ne 120) {
        throw "Expected one affected date and 120 known tokens. Got $($snap.partialDays.Count) dates, $($snap.buckets.Count) buckets."
    }
    $peer=Receive-UsageSnapshot $snap
    $expectedSlots=5,10,15 | ForEach-Object { $origin.AddMinutes($_).ToUnixTimeSeconds() }
    if (($peer.gapSlots -join ',') -ne ($expectedSlots -join ',') -or !$peer.ContainsKey('gapInfo') -or
        $peer.gapInfo.ContainsKey('openUntil') -or $peer.gapInfo.ranges.Count -ne 1 -or
        [long]$peer.gapInfo.ranges[0][0] -ne $expectedSlots[0] -or [long]$peer.gapInfo.ranges[0][1] -ne $expectedSlots[2]) {
        throw 'Peer lost the bounded five-minute gap or structured range'
    }
    $coverage=$sync.GetMethod('CalibrationGaps',$flags).Invoke($null,@($codec.DeserializeObject('{}')))
    $sync.GetMethod('AddPeerGaps',$flags).Invoke($null,@($peer,$coverage))
    if ($missing.Invoke($null,@($coverage,$origin.AddDays(-20).UtcTicks,$origin.AddDays(-20).AddMinutes(4).UtcTicks)) -or
        $missing.Invoke($null,@($coverage,$origin.UtcTicks,$origin.AddMinutes(4).UtcTicks)) -or
        !$missing.Invoke($null,@($coverage,$origin.AddMinutes(10).UtcTicks,$origin.AddMinutes(11).UtcTicks)) -or
        $missing.Invoke($null,@($coverage,$origin.AddMinutes(20).UtcTicks,$cut.UtcTicks))) {
        throw 'Peer must only veto samples intersecting the three transmitted slots'
    }
    # Each format has one unique slot on the same day. Together the expanded
    # arrays exceed the v3 attachment budget. Neither detail can be silently lost.
    $mixed=$codec.DeserializeObject('{"models":[],"buckets":[],"gapInfo":{"v":1}}')
    $mixed['partialDays']=[object[]](0..90 | ForEach-Object { $origin.AddDays($_-90).ToString('yyyy-MM-dd') })
    $common=[long[]](24800..1 | ForEach-Object { $expectedSlots[0]-300L*$_ })
    $mixed['gapSlots']=[long[]]($common+$expectedSlots[0])
    $mixed.gapInfo['slots']=[long[]]($common+$expectedSlots[1])
    $local=$sync.GetMethod('LocalGapSnapshot',$flags).Invoke($null,@($mixed))
    $remote=Receive-UsageSnapshot $mixed
    foreach ($view in $remote,$local) {
        $mask=$sync.GetMethod('CalibrationGaps',$flags).Invoke($null,@($codec.DeserializeObject('{}')))
        $sync.GetMethod('AddPeerGaps',$flags).Invoke($null,@($view,$mask))
        foreach ($minute in 6,11) {
            if (!$missing.Invoke($null,@($mask,$origin.AddMinutes($minute).UtcTicks,$origin.AddMinutes($minute+1).UtcTicks))) {
                throw "Local coverage or oversized v3 attachment lost a unique slot at minute $minute"
            }
        }
    }
    Write-UsagePage middle 12 130 30
    $fixed=Invoke-WorkerScan upload $true $request
    if ($fixed.snapshot.partialDays.Count -or $fixed.snapshot.gapSlots -or
        ($fixed.snapshot.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum -ne 150) {
        throw 'Exact predecessor must close the gap without double counting'
    }
    # An older malformed record must not allow re-counting a response spanning
    # an already observed counter. Keep the gap while withholding the overlap.
    Write-UsagePage fault 1 -1 -1
    Write-UsagePage tail 16 150 60
    foreach ($pass in 1..2) {
        $overlap=(Invoke-WorkerScan upload $true $request).snapshot
        if ($overlap.partialDays.Count -ne 1 -or
            ($overlap.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum -ne 130) {
            throw "Overlapping usage was counted or an unrelated API gap leaked on pass $pass"
        }
    }
    Write-UsagePage tail 16 150 20
    $restored=(Invoke-WorkerScan upload $true $request).snapshot
    if ($restored.partialDays.Count -ne 1 -or
        ($restored.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum -ne 150) {
        throw 'An old fault must not prevent exact recovery after a new anchor'
    }

    # Verify real packaged worker exact token_usage_record prefix reconciliation and cross-file response_id clearing.
    $recTmp=Join-Path $tmp 'rec-worker'
    $null=New-Item -ItemType Directory -Path "$recTmp\home\sessions" -Force
    $recExe=(Copy-Item -LiteralPath $exe -Destination $recTmp -PassThru).FullName
    [IO.File]::WriteAllText("$recTmp\home\auth.json",'{"tokens":{"account_id":"gap-fixture","access_token":"fixture"}}')
    $recHist=New-Item -ItemType Directory -Path "$recTmp\account-usage-history\$hash" -Force
    [IO.File]::WriteAllLines("$recHist\2026-12-22.jsonl",[string[]]$observations)
    function Invoke-RecWorker($req) {
        $psi=[Diagnostics.ProcessStartInfo]::new($recExe,'--usage-worker')
        $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
        $psi.RedirectStandardInput=$true; $psi.RedirectStandardOutput=$true
        $psi.EnvironmentVariables['CODEX_HOME']="$recTmp\home"
        $p=[Diagnostics.Process]::Start($psi)
        try {
            $p.StandardInput.WriteLine(($req|ConvertTo-Json -Depth 6 -Compress))
            $p.StandardInput.WriteLine('-'); $p.StandardInput.WriteLine('-'); $p.StandardInput.Close()
            $rd=$p.StandardOutput.ReadToEndAsync()
            if (!$p.WaitForExit(15000)) { $p.Kill(); throw 'rec worker timeout' }
            $lines=$rd.Result -split '\r?\n'
            if ($p.ExitCode -ne 0) { throw "rec worker exited $($p.ExitCode)" }
            return $codec.DeserializeObject($lines[0])
        } finally { $p.Dispose() }
    }
    $recLines=@(
        (@{timestamp=$origin.AddMinutes(8).ToString('o');type='session_meta';payload=@{id='rec-t1';session_id='rec-s1';creator_account_id=$identity;account_scoped=$true;model_provider='openai'}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp=$origin.AddMinutes(8).ToString('o');type='event_msg';payload=@{type='task_started';root_turn_id='rt1';turn_id='rt1'}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp=$origin.AddMinutes(8).AddSeconds(15).ToString('o');type='token_usage_record';payload=@{thread_id='rec-t1';root_turn_id='rt1';response_id='w-resp-1';model='gpt-6.3-astra';usage=@{input_tokens=100;cached_input_tokens=0;output_tokens=0;total_tokens=100}}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp=$origin.AddMinutes(12).ToString('o');type='token_usage_record';payload=@{thread_id='rec-t1';root_turn_id='rt1';response_id='w-resp-2';model='gpt-6.3-astra';usage=@{input_tokens=30;cached_input_tokens=0;output_tokens=0;total_tokens=30}}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp=$origin.AddMinutes(16).ToString('o');type='token_usage_record';payload=@{thread_id='rec-t1';root_turn_id='rt1';response_id='w-resp-3';model='gpt-6.3-astra';usage=@{input_tokens=20;cached_input_tokens=0;output_tokens=0;total_tokens=20}}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp=$origin.AddMinutes(16).AddMilliseconds(500).ToString('o');type='event_msg';payload=@{type='token_count';info=@{total_token_usage=@{input_tokens=150;cached_input_tokens=0;output_tokens=0;total_tokens=150};last_token_usage=@{input_tokens=20;cached_input_tokens=0;output_tokens=0;total_tokens=20}};rate_limits=@{limit_id='codex';plan_type='pro';secondary=@{used_percent=6;window_minutes=10080;resets_at=$deadline}}}} | ConvertTo-Json -Compress -Depth 6)
    )
    # A worker can exit between the response records and the cumulative event.
    $tailFile="$recTmp\home\sessions\rec-tail.jsonl"
    [IO.File]::WriteAllLines($tailFile,[string[]]$recLines[0..3])
    $beforeCount=Invoke-RecWorker $request
    if (!$beforeCount.ok -or $beforeCount.snapshot.buckets.Count) { throw 'Unconfirmed records entered totals before the first counter' }
    [IO.File]::AppendAllLines($tailFile,[string[]]$recLines[4..5])
    $recOut=Invoke-RecWorker $request
    $recPeer=Receive-UsageSnapshot $recOut.snapshot
    if ($recPeer.partialDays.Count -ne 1 -or ($recPeer.gapSlots -join ',') -ne ($expectedSlots -join ',') -or
        !$recPeer.ContainsKey('gapInfo') -or $recPeer.gapInfo.ContainsKey('openUntil') -or
        ($recPeer.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum -ne 20) {
        throw 'Packaged worker did not narrow token_usage_record prefix to 3 slots with 20 confirmed tokens'
    }
    # Persist more than 512 pending responses across a worker restart. The first
    # repeated ID beyond that boundary invalidates the proof, even if sums match.
    $longPrefix=foreach ($i in 1..513) {
        $record=$recLines[2] | ConvertFrom-Json
        $record.timestamp=$origin.AddMinutes(8).AddMilliseconds(500*$i).ToString('o')
        $record.payload.response_id="prefix-$i"
        $record | ConvertTo-Json -Compress -Depth 5
    }
    $count=$recLines[5] | ConvertFrom-Json
    $count.payload.info.total_token_usage.input_tokens=51320
    $count.payload.info.total_token_usage.total_tokens=51320
    foreach ($repeat in $false,$true) {
        & {
            $tmp=Join-Path $tmp "long-$repeat"
            $null=New-Item -ItemType Directory -Path "$tmp\home\sessions","$tmp\account-usage-history\$hash" -Force
            Copy-Item -LiteralPath "$recTmp\home\auth.json" -Destination "$tmp\home\auth.json"
            [IO.File]::WriteAllLines("$tmp\account-usage-history\$hash\2026-12-22.jsonl",[string[]]$observations)
            $exe=(Copy-Item -LiteralPath $exe -Destination $tmp -PassThru).FullName
            $file="$tmp\home\sessions\long.jsonl"
            $lines=$recLines[0..1]+$longPrefix
            if ($repeat) { $lines[-1]=$lines[-1].Replace('prefix-513','prefix-1') }
            [IO.File]::WriteAllLines($file,[string[]]$lines)
            if ($Rule15Helper) { Copy-Item -LiteralPath $Rule15Helper -Destination $exe -Force }
            if ((Invoke-WorkerScan upload $true $request).snapshot.buckets.Count) { throw 'Billed pending responses' }
            if ($Rule15Helper) {
                Move-Item -LiteralPath $file -Destination "$tmp\detached"
                Copy-Item -LiteralPath "$recTmp\CodexNativeQuotaPatch.next.exe" -Destination $exe -Force
                if ((Invoke-WorkerScan upload $true $request).snapshot.buckets.Count) { throw 'Billed detached prefix' }
                Move-Item -LiteralPath "$tmp\detached" -Destination $file
            }
            [IO.File]::AppendAllLines($file,[string[]]@($recLines[4],($count | ConvertTo-Json -Compress -Depth 6)))
            foreach ($pass in 1,2) {
                $peer=Receive-UsageSnapshot (Invoke-WorkerScan upload $true $request).snapshot
                $sum=[long](($peer.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum)
                $slots=if ($repeat) { $prefix } else { $expectedSlots }
                if ($sum -ne 20 -or $peer.gapInfo.ContainsKey('openUntil') -ne $repeat -or
                    ($peer.gapSlots -join ',') -ne ($slots -join ',') -or
                    $peer.ContainsKey('gapEvidence')) {
                    throw "Long prefix pass $pass (duplicate=$repeat) got $($peer.partialDays.Count) dates, $($peer.gapSlots.Count) slots, evidence=$($peer.ContainsKey('gapEvidence')) and $sum tokens."
                }
            }
        }
    }
    # Exact prefix, but authentication begins after the first response or after
    # all responses. Attribution changes, the independently proven times do not.
    foreach ($delay in 10,20) {
        $late = Join-Path $tmp "late-$delay"
        $null=New-Item -ItemType Directory -Path "$late\home\sessions" -Force
        $null=New-Item -ItemType Directory -Path "$late\account-usage-history\$hash" -Force
        Copy-Item -LiteralPath "$recTmp\home\auth.json" -Destination "$late\home\auth.json"
        $lateHistory=foreach ($t in @($origin.AddMinutes($delay),$cut)) {
            @{at=$t.ToString('o');used=6;reset=$deadline;segment='fixture'} | ConvertTo-Json -Compress
        }
        [IO.File]::WriteAllLines("$late\account-usage-history\$hash\2026-12-22.jsonl",[string[]]$lateHistory)
        [IO.File]::WriteAllLines("$late\home\sessions\response.jsonl",[string[]]$recLines)
        $lateExe=(Copy-Item -LiteralPath $exe -Destination $late -PassThru).FullName
        if ($PreviousHelper) {
            # Start with the actual v3.7.3 database, including its serialized scanner state.
            Copy-Item -LiteralPath $PreviousHelper -Destination $lateExe -Force
            $seed=& { $tmp=$late; $exe=$lateExe; Invoke-WorkerScan upload $true $request }
            $orig=Receive-UsageSnapshot $seed.snapshot
            if (!$orig.gapInfo.ContainsKey('openUntil') -or $orig.partialDays.Count -ne 91 -or
                ($orig.gapSlots -join ',') -ne ($prefix -join ',')) { throw 'Unexpected original v3.7.3 gap' }
            $file=Join-Path $late 'home\sessions\response.jsonl'
            $detached=Join-Path $late 'detached'
            if ($delay -eq 20) { Move-Item -LiteralPath $file -Destination $detached }
            Copy-Item -LiteralPath $exe -Destination $lateExe -Force
        }
        foreach ($pass in 1,2) {
            $lateResult=& { $tmp=$late; $exe=$lateExe; Invoke-WorkerScan upload $true $request }
            $latePeer=Receive-UsageSnapshot $lateResult.snapshot
            $known=if ($delay -eq 10) { 20 } else { 0 }
            $amount=[long](($latePeer.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum)
            $lateGaps=$sync.GetMethod('CalibrationGaps',$flags).Invoke($null,@($codec.DeserializeObject('{}')))
            $sync.GetMethod('AddPeerGaps',$flags).Invoke($null,@($latePeer,$lateGaps))
            if ($latePeer.partialDays.Count -ne 1 -or ($latePeer.gapSlots -join ',') -ne ($expectedSlots -join ',') -or
                $latePeer.gapInfo.ContainsKey('openUntil') -or $latePeer.gapInfo.ranges.Count -ne 1 -or
                [long]$latePeer.gapInfo.ranges[0][0] -ne $expectedSlots[0] -or
                [long]$latePeer.gapInfo.ranges[0][1] -ne $expectedSlots[2] -or $amount -ne $known -or
                $missing.Invoke($null,@($lateGaps,$origin.AddDays(-20).UtcTicks,$origin.AddDays(-20).AddMinutes(4).UtcTicks)) -or
                !$missing.Invoke($null,@($lateGaps,$origin.AddMinutes(8).UtcTicks,$origin.AddMinutes(17).UtcTicks)) -or
                $missing.Invoke($null,@($lateGaps,$origin.AddMinutes(20).UtcTicks,$cut.UtcTicks))) {
                throw "Late auth minute $delay pass $pass. Expected 3 slots, $known confirmed. Got $($latePeer.partialDays.Count) dates, $($latePeer.gapSlots.Count) slots, $amount confirmed."
            }
            if ($PreviousHelper -and $delay -eq 20 -and $pass -eq 1) {
                Move-Item -LiteralPath $detached -Destination $file
            }
        }
        if ($PreviousHelper) { Write-Output "v3.7.3 upgrade, first authentication at minute $delay. 91 dates to 3 slots, $known confirmed tokens, stable across two scans." }
        # A history-only switch affects ownership, not independently proven response times.
        if ($delay -eq 10) {
            $otherKey=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@('other-fixture'))
            $otherHash=$otherKey.Replace('+','-').Replace('/','_').TrimEnd('=')
            $otherDeadline=$origin.AddDays(5).ToUnixTimeSeconds()
            $null=New-Item -ItemType Directory -Path "$late\account-usage-history\$otherHash" -Force
            $otherFile="$late\account-usage-history\$otherHash\2026-12-22.jsonl"
            [IO.File]::WriteAllLines($otherFile,[string[]]@(
                (@{at=$origin.AddMinutes(11).ToString('o');used=3;reset=$otherDeadline;segment='other'} | ConvertTo-Json -Compress),
                (@{at=$origin.AddMinutes(12).ToString('o');used=3;reset=$otherDeadline;segment='other'} | ConvertTo-Json -Compress)
            ))
            $switched=& { $tmp=$late; $exe=$lateExe; Invoke-WorkerScan upload $true $request }
            $peer=Receive-UsageSnapshot $switched.snapshot
            if ($peer.partialDays.Count -ne 1 -or $peer.gapInfo.ContainsKey('openUntil') -or
                ($peer.gapSlots -join ',') -ne ($expectedSlots -join ',') -or $peer.buckets.Count) {
                throw "Unconfirmed account switch must protect 3 slots without assigning usage. Got $($peer.partialDays.Count) dates, $($peer.buckets.Count) buckets."
            }
            # Switch back before the last response. The last 20 tokens belong to A,
            # but the earlier range must still be visible to B.
            $back=@{at=$origin.AddMinutes(14).ToString('o');used=6;reset=$deadline;segment='fixture'} | ConvertTo-Json -Compress
            [IO.File]::WriteAllLines("$late\account-usage-history\$hash\2026-12-22.jsonl",[string[]]@($lateHistory[0],$back,$lateHistory[1]))
            foreach ($account in $identity,'other-fixture') {
                $accountKey=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@($account))
                $accountRequest=@{kind='upload';key=$accountKey;at=$cut.UtcTicks;ledger=$true}
                [IO.File]::WriteAllText("$late\home\auth.json",'{"tokens":{"account_id":"'+$account+'","access_token":"fixture"}}')
                $reply=& { $tmp=$late; $exe=$lateExe; Invoke-WorkerScan upload $true $accountRequest }
                $peer=& { $hash=$accountKey.Replace('+','-').Replace('/','_').TrimEnd('='); Receive-UsageSnapshot $reply.snapshot }
                $expect=if ($account -eq $identity) { 20 } else { 0 }
                $sum=[long](($peer.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum)
                if ($peer.partialDays.Count -ne 1 -or ($peer.gapSlots -join ',') -ne ($expectedSlots -join ',') -or
                    $peer.gapInfo.ContainsKey('openUntil') -or $sum -ne $expect) {
                    throw "Switch-back lost shared gap or misattributed usage for $account. Got $($peer.partialDays.Count) dates, $($peer.gapSlots.Count) slots and $sum tokens."
                }
            }
            Copy-Item -LiteralPath "$recTmp\home\auth.json" -Destination "$late\home\auth.json" -Force
            Remove-Item -LiteralPath $otherFile -Force
            $null=New-Item -ItemType Directory -Path "$late\home\archived_sessions" -Force
            $rawBytes=[Text.Encoding]::UTF8.GetBytes(($recLines -join "`n")+"`n")
            $zstFrame=[byte[]]@(0x28,0xb5,0x2f,0xfd,0xa0)+[BitConverter]::GetBytes($rawBytes.Length)+
                ([BitConverter]::GetBytes(($rawBytes.Length -shl 3) -bor 1)[0..2])+$rawBytes
            [IO.File]::WriteAllBytes("$late\home\archived_sessions\response.jsonl.zst",$zstFrame)
            Remove-Item -LiteralPath "$late\home\sessions\response.jsonl" -Force
            $archived=& { $tmp=$late; $exe=$lateExe; Invoke-WorkerScan upload $true $request }
            $archivedPeer=Receive-UsageSnapshot $archived.snapshot
            $archivedSum=[long](($archivedPeer.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum)
            if ($archivedPeer.partialDays.Count -ne 1 -or ($archivedPeer.gapSlots -join ',') -ne ($expectedSlots -join ',') -or
                $archivedPeer.gapInfo.ContainsKey('openUntil') -or $archivedSum -ne 20) {
                throw "Rotated .jsonl.zst archive lost bounded 3-slot proof: $($archivedPeer.partialDays.Count) dates, $archivedSum confirmed"
            }
        }
    }
    $recHead=@(
        (@{timestamp=$origin.AddMinutes(8).ToString('o');type='session_meta';payload=@{id='rec-orig';session_id='rec-s0';creator_account_id=$identity;account_scoped=$true;model_provider='openai'}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp=$origin.AddMinutes(8).ToString('o');type='event_msg';payload=@{type='task_started';root_turn_id='rt1';turn_id='rt1'}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp=$origin.AddMinutes(8).AddSeconds(15).ToString('o');type='token_usage_record';payload=@{thread_id='rec-orig';root_turn_id='rt1';response_id='w-resp-1';model='gpt-6.3-astra';usage=@{input_tokens=100;cached_input_tokens=0;output_tokens=0;total_tokens=100}}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp=$origin.AddMinutes(8).AddSeconds(16).ToString('o');type='event_msg';payload=@{type='token_count';info=@{total_token_usage=@{input_tokens=100;cached_input_tokens=0;output_tokens=0;total_tokens=100};last_token_usage=@{input_tokens=100;cached_input_tokens=0;output_tokens=0;total_tokens=100}};rate_limits=@{limit_id='codex';plan_type='pro';secondary=@{used_percent=6;window_minutes=10080;resets_at=$deadline}}}} | ConvertTo-Json -Compress -Depth 6),
        (@{timestamp=$origin.AddMinutes(12).ToString('o');type='token_usage_record';payload=@{thread_id='rec-orig';root_turn_id='rt1';response_id='w-resp-2';model='gpt-6.3-astra';usage=@{input_tokens=30;cached_input_tokens=0;output_tokens=0;total_tokens=30}}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp=$origin.AddMinutes(12).AddSeconds(1).ToString('o');type='event_msg';payload=@{type='token_count';info=@{total_token_usage=@{input_tokens=130;cached_input_tokens=0;output_tokens=0;total_tokens=130};last_token_usage=@{input_tokens=30;cached_input_tokens=0;output_tokens=0;total_tokens=30}};rate_limits=@{limit_id='codex';plan_type='pro';secondary=@{used_percent=6;window_minutes=10080;resets_at=$deadline}}}} | ConvertTo-Json -Compress -Depth 6)
    )
    $headFile="$recTmp\home\sessions\rec-head.jsonl"
    foreach ($badCopy in @(
        (($recHead -join "`n").Replace('rt1','wrong-turn')),
        (($recHead -join "`n").Replace($identity,'wrong-creator')),
        (($recHead -join "`n").Replace($origin.AddMinutes(8).AddSeconds(15).ToString('o'),$origin.AddMinutes(8).AddSeconds(14).ToString('o')))
    )) {
        [IO.File]::WriteAllText($headFile,$badCopy+"`n")
        $conflict=Receive-UsageSnapshot (Invoke-RecWorker $request).snapshot
        if ($conflict.partialDays.Count -ne 91 -or !$conflict.gapInfo.ContainsKey('openUntil')) {
            throw "A conflicting response copy must revoke the bounded prefix back to 91 days (got $($conflict.partialDays.Count) dates)"
        }
    }
    [IO.File]::WriteAllLines($headFile,[string[]]$recHead)
    # A segment break between responses prevents Stage 2 clearing (could be an
    # unobserved account switch), while Stage 1 still bounds the gap to 3 slots.
    $splitHistory=@(
        (@{at=$origin.ToString('o');used=6;reset=$deadline;segment='one'} | ConvertTo-Json -Compress),
        (@{at=$origin.AddMinutes(13).ToString('o');used=6;reset=$deadline;segment='one'} | ConvertTo-Json -Compress),
        (@{at=$origin.AddMinutes(14).ToString('o');used=6;reset=$deadline;segment='two'} | ConvertTo-Json -Compress),
        (@{at=$cut.ToString('o');used=6;reset=$deadline;segment='two'} | ConvertTo-Json -Compress)
    )
    [IO.File]::WriteAllLines("$recHist\2026-12-22.jsonl",[string[]]$splitHistory)
    $recSplit=Receive-UsageSnapshot (Invoke-RecWorker $request).snapshot
    if ($recSplit.partialDays.Count -ne 1 -or ($recSplit.gapSlots -join ',') -ne ($expectedSlots -join ',') -or
        !$recSplit.ContainsKey('gapInfo') -or $recSplit.gapInfo.ContainsKey('openUntil') -or
        $recSplit.gapInfo.ranges.Count -ne 1 -or
        [long]$recSplit.gapInfo.ranges[0][0] -ne $expectedSlots[0] -or
        [long]$recSplit.gapInfo.ranges[0][1] -ne $expectedSlots[2]) {
        throw "Segment break must keep 3 bounded slots without clearing: got $($recSplit.partialDays.Count) dates, $($recSplit.gapSlots.Count) slots"
    }
    [IO.File]::WriteAllLines("$recHist\2026-12-22.jsonl",[string[]]$observations)
    $recCleared=Receive-UsageSnapshot (Invoke-RecWorker $request).snapshot
    if ($recCleared.partialDays.Count -ne 0 -or $recCleared.ContainsKey('gapInfo') -or
        ($recCleared.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum -ne 150) {
        throw 'Packaged worker did not eliminate gap via cross-file response_id without double-counting'
    }
    # A verified page can be overwritten at the same path before the next worker starts.
    # Keep its original time, do not bill it twice when it later returns under another name.
    & {
        $tmp=Join-Path $tmp 'rewrite'
        $null=New-Item -ItemType Directory -Path "$tmp\home\sessions","$tmp\account-usage-history\$hash" -Force
        Copy-Item -LiteralPath "$recTmp\home\auth.json" -Destination "$tmp\home\auth.json"
        [IO.File]::WriteAllLines("$tmp\account-usage-history\$hash\2026-12-22.jsonl",[string[]]$observations)
        $newWorker=$exe
        $exe=(Copy-Item -LiteralPath $newWorker -Destination $tmp -PassThru).FullName
        if ($Rule15Helper) { Copy-Item -LiteralPath $Rule15Helper -Destination $exe -Force }
        Write-UsagePage rollout 8 100 100
        $initial=Receive-UsageSnapshot (Invoke-WorkerScan upload $true $request).snapshot
        if ($initial.partialDays.Count -or $initial.buckets[0][2] -ne 100) { throw 'Missing verified predecessor' }
        if ($Rule15Helper) { Copy-Item -LiteralPath $newWorker -Destination $exe -Force }
        Write-UsagePage rollout 16 150 20
        foreach ($pass in 1,2,3) {
            if ($pass -eq 3) { Write-UsagePage returned 8 100 100 }
            $peer=Receive-UsageSnapshot (Invoke-WorkerScan upload $true $request).snapshot
            $sum=[long](($peer.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum)
            if ($sum -ne 120 -or $peer.partialDays.Count -ne 1 -or ($peer.gapSlots -join ',') -ne ($expectedSlots -join ',') -or
                $peer.gapInfo.ContainsKey('openUntil')) {
                throw "Same-path rollover pass $pass lost evidence. Got $($peer.partialDays.Count) dates, $($peer.gapSlots.Count) slots and $sum tokens."
            }
        }
        Write-UsagePage middle 12 130 30
        $closed=Receive-UsageSnapshot (Invoke-WorkerScan upload $true $request).snapshot
        if ($closed.partialDays.Count -or ($closed.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum -ne 150) {
            throw 'A restored middle response did not close the remaining gap exactly once'
        }
    }
    # Synthetic 22-stream replay. Resolving the newest gap must expose the
    # previous open end, without relaxing protection just because an amount matches.
    & {
        $tmp=Join-Path $tmp 'many-streams'
        $null=New-Item -ItemType Directory -Path "$tmp\home\sessions","$tmp\account-usage-history\$hash" -Force
        Copy-Item -LiteralPath "$recTmp\home\auth.json" -Destination "$tmp\home\auth.json"
        [IO.File]::WriteAllLines("$tmp\account-usage-history\$hash\2026-12-22.jsonl",[string[]]$observations)
        $exe=(Copy-Item -LiteralPath $exe -Destination $tmp -PassThru).FullName
        $older=[DateTimeOffset]::Parse('2026-12-03T08:10:00Z')
        & {
            $origin=$older.AddHours(-1)
            $deadline=$older.AddDays(3).ToUnixTimeSeconds()
            foreach ($i in 0..20) {
                Write-UsagePage "page-$i" (60-$i) (200+$i) 10 -Stream "old-$i"
            }
        }
        Write-UsagePage latest 16 494959217 20 -Stream 'current'
        foreach ($stage in 'initial','unrelated','related','copy') {
            if ($stage -eq 'unrelated') { Write-UsagePage other 4 494959197 494959197 -Stream 'other' }
            if ($stage -eq 'related') { Write-UsagePage head 5 494959197 494959197 -Stream 'current' }
            if ($stage -eq 'copy') { Copy-Item -LiteralPath "$tmp\home\sessions\head.jsonl" -Destination "$tmp\home\sessions\copy.jsonl" }
            $peer=Receive-UsageSnapshot (Invoke-WorkerScan upload $true $request).snapshot
            $gaps=$sync.GetMethod('CalibrationGaps',$flags).Invoke($null,@($codec.DeserializeObject('{}')))
            $sync.GetMethod('AddPeerGaps',$flags).Invoke($null,@($peer,$gaps))
            $blocked=$missing.Invoke($null,@($gaps,$origin.AddDays(-10).UtcTicks,$origin.AddDays(-10).AddMinutes(4).UtcTicks))
            $unresolved=$stage -in 'initial','unrelated'
            $end=if ($unresolved) { $origin.AddMinutes(15) } else { $older }
            $sum=($peer.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum
            $expected=@{initial=20;unrelated=494959217;related=989918414;copy=989918414}
            if ($blocked -ne $unresolved -or [long]$peer.gapInfo.openUntil -ne $end.ToUnixTimeSeconds() -or $sum -ne $expected[$stage]) {
                throw "22-stream replay ($stage) got end=$($peer.gapInfo.openUntil) blocked=$blocked tokens=$sum"
            }
        }
    }
    Write-Host 'Worker open prefix, bounded v3 upload, token_usage_record reconciliation, receiver coverage, API isolation and overlap recovery passed'
}
function Test-WorkerInitialBalanceCalibration([string]$tmp,[string]$previousExe) {
    # End-to-end real packaged --usage-worker + v3 envelope + RollingBook proof regressions.
    $null=New-Item -ItemType Directory -Path "$tmp\peer\home\sessions","$tmp\owner\logs\sessions" -Force
    $peerExe=(Copy-Item -LiteralPath $exe -Destination "$tmp\peer" -PassThru).FullName
    $model='gpt-6-astra'
    $now=[DateTimeOffset]::Now
    $todayStart=New-Object DateTimeOffset($now.Date)
    $first=$todayStart.AddDays(-4).ToUniversalTime()
    $reset=$first.AddDays(7).ToUnixTimeSeconds()
    $identity='peer-a-worker-fixture'
    $acctKey=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@($identity))
    $acctHash=$acctKey.Replace('+','-').Replace('/','_').TrimEnd('=')
    $null=New-Item -ItemType Directory -Path "$tmp\owner\account-usage-history\$acctHash" -Force
    $wireKey=[byte[]](10..41)
    [IO.File]::WriteAllText("$tmp\peer\home\auth.json",'{"tokens":{"account_id":"peer-a-worker-fixture","access_token":"fixture"}}')
    $peerHist=New-Item -ItemType Directory -Path "$tmp\peer\account-usage-history\$acctHash" -Force
    for ($d=0; $d -le 5; $d++) {
        $dayAt=$first.AddDays($d)
        for ($h=0; $h -le 6; $h++) {
            $t=$dayAt.AddHours($h)
            $line=@{at=$t.ToString('o');used=(10*$d);reset=$reset;segment='peer-a-seg'} | ConvertTo-Json -Compress
            [IO.File]::AppendAllText("$peerHist\$($t.UtcDateTime.ToString('yyyy-MM-dd')).jsonl",$line+[char]10)
        }
    }
    function Invoke-PeerUpload([string]$workerPath,[string]$homeDir,[DateTimeOffset]$at) {
        $psi=[Diagnostics.ProcessStartInfo]::new($workerPath,'--usage-worker')
        $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
        $psi.RedirectStandardInput=$true; $psi.RedirectStandardOutput=$true
        $psi.EnvironmentVariables['CODEX_HOME']=$homeDir
        $p=[Diagnostics.Process]::Start($psi)
        try {
            $req=@{kind='upload';key=$acctKey;at=$at.UtcTicks;ledger=$true}
            $p.StandardInput.WriteLine(($req | ConvertTo-Json -Depth 6 -Compress))
            $p.StandardInput.WriteLine('-'); $p.StandardInput.WriteLine('-'); $p.StandardInput.Close()
            $rd=$p.StandardOutput.ReadToEndAsync()
            if (!$p.WaitForExit(15000)) { $p.Kill(); throw 'peer worker timeout' }
            $lines=$rd.Result -split '\r?\n'
            if ($p.ExitCode -ne 0) { throw "peer worker exited $($p.ExitCode)" }
            return $codec.DeserializeObject($lines[0])
        } finally { $p.Dispose() }
    }
    $script:lastWrapWire=$null
    function Wrap-PeerV3($snap,[DateTimeOffset]$at) {
        $copy=$codec.DeserializeObject($codec.Serialize($snap))
        $copy['format']='codex-bar-sync'; $copy['v']=3; $copy['accountHash']=$acctHash
        $copy['memberId']='peer-a'; $copy['nickname']='Peer A'; $copy['bucketSeconds']=300; $copy['retentionDays']=90
        $wire=$sync.GetMethod('UploadBody',$flags).Invoke($null,@($copy,$at.ToUnixTimeSeconds(),$wireKey,'grp','peer-a',$null,$false))
        $script:lastWrapWire=$wire
        $peer=$sync.GetMethod('Decrypt',$flags).Invoke($null,@($wire.blob,$wireKey,'grp','peer-a',$acctHash))
        [void]$sync.GetMethod('AttachPaid',$flags).Invoke($null,@($peer,$wire.blob,$wire.paidBlob,$wireKey,'grp','peer-a'))
        $peer['relayUpdatedAt']=$at.ToUniversalTime().ToString('o')
        $peer['scanBinding']=[Convert]::ToBase64String([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($wire.blob+'|'+$wire.paidBlob))).Replace('+','-').Replace('/','_').TrimEnd('=')
        return $peer
    }
    function Write-SessionFile([string]$dirPath,[string]$name,[string]$sid,[DateTimeOffset]$metaAt,[object[]]$events,[string]$provider='openai') {
        $meta=@{timestamp=$metaAt.ToString('o');type='session_meta';payload=@{id=$sid;session_id=$sid;creator_account_id=$identity;account_scoped=$true;model_provider=$provider}}
        $out=@(($meta | ConvertTo-Json -Compress -Depth 6))
        foreach ($ev in $events) {
            if ($ev -is [string]) { $out += $ev }
            else { $out += ($ev | ConvertTo-Json -Compress -Depth 8) }
        }
        [IO.File]::WriteAllLines("$dirPath\$name.jsonl",[string[]]$out)
    }
    function New-TokenEvent([DateTimeOffset]$at,[long]$total,[long]$last,[int]$usedPct,[bool]$withRateLimits=$true,[string]$plan='pro') {
        $info=@{total_token_usage=@{input_tokens=$total;cached_input_tokens=0;output_tokens=0;total_tokens=$total}}
        if ($last -ge 0) { $info['last_token_usage']=@{input_tokens=$last;cached_input_tokens=0;output_tokens=0;total_tokens=$last} }
        $payload=@{type='token_count';info=$info}
        if ($withRateLimits) {
            $payload['rate_limits']=@{limit_id='codex';plan_type=$plan;secondary=@{used_percent=$usedPct;window_minutes=10080;resets_at=$reset}}
        }
        return @{timestamp=$at.ToString('o');type='event_msg';payload=$payload}
    }
    # Use a fresh assembly load (not PanelReader) so Owner ApplyCycle writes rolling-v1.json to disk.
    $calParent=[Reflection.Assembly]::Load($assembly).GetType('CodexNativeQuotaPatch')
    $calSync=$calParent.GetNestedType('UsageSync','NonPublic')
    $localUsage=$calParent.GetNestedType('LocalUsage','NonPublic')
    $billingType=$localUsage.GetNestedType('Billing','Public')
    $chargeType=$calSync.GetNestedType('Charge','Public')
    $gapDaysType=$calSync.GetNestedType('GapDays','Public')
    $peerViewType=$calSync.GetNestedType('PeerView','Public')
    $sampleType=$localUsage.GetNestedType('WeeklyLogSample','Public')
    $missingFn=$calSync.GetMethod('MissingUsage',$flags)
    $compactFn=$calSync.GetMethod('CompactGapInfo',$flags)
    $source=$codec.DeserializeObject(('{"selectedPlan":"pro200","apiModels":{"'+$model+'":1800},"models":{"'+$model+'":5000000},"status":"ok","referenceKind":"current"}'))
    $cycle=$codec.DeserializeObject(('{"startAt":"'+$first.ToString('o')+'","resetAt":'+$reset+',"kind":"weekly"}'))
    $ownerRoot="$tmp\owner"
    [void]$calParent.GetNestedType('ReferencePlans','NonPublic').GetMethod('Write').Invoke($null,@([string]$ownerRoot,$acctKey,'pro200'))
    $cfg=$codec.DeserializeObject('{"groupId":"grp","memberId":"owner","role":"admin","enabled":true,"shareSamples":true,"estimateMode":"rolling"}')
    [void]$calSync.GetMethod('SaveConfig',$flags).Invoke($null,@([string]$ownerRoot,$acctHash,$cfg,$null))
    $cachePath=$calSync.GetMethod('CachePath',$flags).Invoke($null,@([string]$ownerRoot,$acctHash))

    function Run-OwnerCycle([string]$rootDir,[DateTimeOffset]$when,$peerSnap,[int]$workDays,[double]$extraDay3Pts=0.0) {
        $cache=$codec.DeserializeObject(('{"groupId":"grp","memberId":"owner","etag":"'+[Guid]::NewGuid().ToString('N')+'","lastSyncAt":"'+$when.ToString('o')+'"}'))
        $pArr=[object[]]::new(1); $pArr[0]=$peerSnap
        $cache['peers']=$pArr
        [void]$calSync.GetMethod('SaveCache',$flags).Invoke($null,@($cachePath,$cache))
        $b=[Activator]::CreateInstance($billingType)
        $rows=[Activator]::CreateInstance([Collections.Generic.List``1].MakeGenericType($chargeType))
        $used=0.0
        for ($i=0; $i -lt $workDays; $i++) {
            $at=$first.AddDays($i).AddHours(2)
            if ($at.AddMinutes(5) -gt $when) { break }
            $b.Observe($at,$used,[double]$reset,0.0)
            $rows.Add([Activator]::CreateInstance($chargeType,@($at.AddMinutes(2).UtcTicks,$model,[long]25000000,[long]0,[long]0,[long]0,[long]0,$false,$true)))
            $used += 10.0
            $b.Observe($at.AddMinutes(5),$used,[double]$reset,0.0)
        }
        if ($extraDay3Pts -gt 0 -and $first.AddDays(3).AddHours(3).AddMinutes(5) -le $when) {
            $d3At=$first.AddDays(3).AddHours(3)
            $b.Observe($d3At,$used,[double]$reset,0.0)
            $rows.Add([Activator]::CreateInstance($chargeType,@($d3At.AddMinutes(2).UtcTicks,$model,[long]25000000,[long]0,[long]0,[long]0,[long]0,$false,$true)))
            $used += $extraDay3Pts
            $b.Observe($d3At.AddMinutes(5),$used,[double]$reset,0.0)
        }
        $b.Observe($when,$used,[double]$reset,0.0)
        $official=[Activator]::CreateInstance([Collections.Generic.List``1].MakeGenericType($sampleType),@(,$b.Points))
        $samples=$b.Points
        $b.Resolve($first,$when)
        $view=[Activator]::CreateInstance($peerViewType,@([string]$rootDir,$acctKey))
        $peersTyped=[Collections.Generic.Dictionary[string,object][]]::new(1); $peersTyped[0]=$peerSnap
        $gapDays=[Activator]::CreateInstance($gapDaysType)
        $null=$calSync.GetMethod('ApplyCycle',$flags).Invoke($null,@([string]$rootDir,$acctKey,$source,$cycle,$when,$when,$when,$samples,$b,$rows,$peersTyped,$true,$gapDays,$official,"$rootDir\logs",$view,$null))
        $loadedCache=$calSync.GetMethod('Cache',$flags).Invoke($null,@($cachePath,$cfg))
        $st=$calSync.GetMethod('Status',$flags).Invoke($null,@([string]$rootDir,'status',$cfg,$loadedCache,"$rootDir\logs",$acctKey))
        $bookPath="$rootDir\account-calibration\$acctHash\pro200\rolling-v1.json"
        $bookObj=if (Test-Path -LiteralPath $bookPath) { $codec.DeserializeObject([IO.File]::ReadAllText($bookPath)) } else { $null }
        return @{ Status=$st; Book=$bookObj; BookPath=$bookPath }
    }

    # W1: Fresh unproven Peer A (total=500123456, last=123456) stays conservative: no fabricated training/validation.
    $w1Dir=Join-Path $tmp 'w1'
    $null=New-Item -ItemType Directory -Path "$w1Dir\home\sessions","$w1Dir\owner\logs\sessions","$w1Dir\account-usage-history\$acctHash","$w1Dir\owner\account-usage-history\$acctHash" -Force
    Copy-Item -LiteralPath "$tmp\peer\home\auth.json" -Destination "$w1Dir\home\auth.json"
    Copy-Item -Path "$peerHist\*" -Destination "$w1Dir\account-usage-history\$acctHash"
    $w1Exe=(Copy-Item -LiteralPath $exe -Destination $w1Dir -PassThru).FullName
    $openingAt=$first.AddDays(3).AddHours(1).AddMinutes(16)
    Write-SessionFile "$w1Dir\home\sessions" 'peer-a-open' 'sid-peer-a-1' $first.AddDays(3) @(
        (New-TokenEvent $openingAt 500123456 123456 30)
    )
    $w1Up=Invoke-PeerUpload $w1Exe "$w1Dir\home" $first.AddDays(3).AddHours(2)
    $w1Peer=Wrap-PeerV3 $w1Up.snapshot $first.AddDays(3).AddHours(2)
    $w1Tokens=[long](($w1Peer.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum)
    $openingSlot=[long]([Math]::Floor($openingAt.ToUnixTimeSeconds()/300)*300)
    if ($w1Tokens -ne 123456 -or $w1Peer.partialDays.Count -ne 91 -or
        !$w1Peer.ContainsKey('gapInfo') -or [long]$w1Peer.gapInfo.openUntil -ne $openingSlot -or
        !$w1Peer.ContainsKey('gapEvidence') -or $w1Peer.gapEvidence.initialSlots.Count -ne 1 -or
        [long]$w1Peer.gapEvidence.initialSlots[0] -ne $openingSlot) {
        throw "W1 unexpected Peer A initial balance upload: tokens=$w1Tokens partial=$($w1Peer.partialDays.Count) evidence=$($w1Peer.ContainsKey('gapEvidence'))"
    }
    $w1Gaps=$calSync.GetMethod('CalibrationGaps',$flags).Invoke($null,@($codec.DeserializeObject('{}')))
    $calSync.GetMethod('AddPeerGaps',$flags).Invoke($null,@($w1Peer,$w1Gaps))
    if (!$missingFn.Invoke($null,@($w1Gaps,$first.AddDays(1).UtcTicks,$first.AddDays(1).AddMinutes(10).UtcTicks)) -or
        $missingFn.Invoke($null,@($w1Gaps,$openingAt.AddMinutes(5).UtcTicks,$openingAt.AddMinutes(10).UtcTicks))) {
        throw 'W1 strict MissingUsage must still protect prior range and allow post-anchor range'
    }
    # Owner has NO prior proven samples -> fresh Peer A initial balance must NOT produce Days or Holdouts on Days 0..2.
    $w1OwnerCfg=$codec.DeserializeObject('{"groupId":"grp","memberId":"owner","role":"admin","enabled":true,"shareSamples":true,"estimateMode":"rolling"}')
    $calSync.GetMethod('SaveConfig',$flags).Invoke($null,@("$w1Dir\owner",$acctHash,$w1OwnerCfg,$null))
    $w1CachePath=$calSync.GetMethod('CachePath',$flags).Invoke($null,@("$w1Dir\owner",$acctHash))
    $w1Cache=$codec.DeserializeObject(('{"groupId":"grp","memberId":"owner","etag":"w1","lastSyncAt":"'+$first.AddDays(3).AddHours(2).ToString('o')+'"}'))
    $w1Cache['peers']=[object[]]@($w1Peer)
    $calSync.GetMethod('SaveCache',$flags).Invoke($null,@($w1CachePath,$w1Cache))
    $b1=[Activator]::CreateInstance($billingType)
    $r1=[Activator]::CreateInstance([Collections.Generic.List``1].MakeGenericType($chargeType))
    for ($i=0; $i -lt 3; $i++) {
        $t=$first.AddDays($i).AddHours(2)
        $b1.Observe($t,[double](10*$i),[double]$reset,0.0)
        $r1.Add([Activator]::CreateInstance($chargeType,@($t.AddMinutes(2).UtcTicks,$model,[long]25000000,[long]0,[long]0,[long]0,[long]0,$false,$true)))
        $b1.Observe($t.AddMinutes(5),[double](10*$i+10),[double]$reset,0.0)
    }
    $b1.Observe($first.AddDays(3).AddHours(2),30.0,[double]$reset,0.0)
    $off1=[Activator]::CreateInstance([Collections.Generic.List``1].MakeGenericType($sampleType),@(,$b1.Points))
    $s1=$b1.Points; $b1.Resolve($first,$first.AddDays(3).AddHours(2))
    $v1=[Activator]::CreateInstance($peerViewType,@("$w1Dir\owner",$acctKey))
    $pt1=[Collections.Generic.Dictionary[string,object][]]::new(1); $pt1[0]=$w1Peer
    $gd1=[Activator]::CreateInstance($gapDaysType)
    $null=$calSync.GetMethod('ApplyCycle',$flags).Invoke($null,@("$w1Dir\owner",$acctKey,$source,$cycle,$first.AddDays(3).AddHours(2),$first.AddDays(3).AddHours(2),$first.AddDays(3).AddHours(2),$s1,$b1,$r1,$pt1,$true,$gd1,$off1,"$w1Dir\owner\logs",$v1,$null))
    $w1Book=$codec.DeserializeObject([IO.File]::ReadAllText("$w1Dir\owner\account-calibration\$acctHash\pro200\rolling-v1.json"))
    if ($w1Book.Days.Count -ne 0 -or $w1Book.Holdouts.Count -ne 0) {
        throw "W1 unproven initial intervals must stay blocked (Days=$($w1Book.Days.Count) Holdouts=$($w1Book.Holdouts.Count))"
    }

    # W2: Proven samples survive unrelated Peer A 500123456/123456 + post-anchor increment + a SECOND initial balance.
    $pDay2=Wrap-PeerV3 (Invoke-PeerUpload $peerExe "$tmp\peer\home" $first.AddDays(2)).snapshot $first.AddDays(2)
    $null=Run-OwnerCycle $ownerRoot $first.AddDays(2) $pDay2 3
    $pDay3Clean=Wrap-PeerV3 (Invoke-PeerUpload $peerExe "$tmp\peer\home" $first.AddDays(3)).snapshot $first.AddDays(3)
    $null=Run-OwnerCycle $ownerRoot $first.AddDays(3) $pDay3Clean 3
    $pDay4Clean=Wrap-PeerV3 (Invoke-PeerUpload $peerExe "$tmp\peer\home" $first.AddDays(4)).snapshot $first.AddDays(4)
    $beforeOpening=Run-OwnerCycle $ownerRoot $first.AddDays(4) $pDay4Clean 4
    if ($beforeOpening.Book.Days.Count -ne 4 -or $beforeOpening.Book.Holdouts.Count -ne 2 -or
        $beforeOpening.Status.estimateAccuracy.status -ne 'current' -or
        @($beforeOpening.Book.Days | Where-Object { $_.Proof -eq $null }).Count -ne 0) {
        throw "W2 expected 4 proven Days and 2 Holdouts before Peer A (Days=$($beforeOpening.Book.Days.Count) Holdouts=$($beforeOpening.Book.Holdouts.Count) Acc=$($beforeOpening.Status.estimateAccuracy.status))"
    }
    # Day 4 (after all 4 proven days & cov=Day 4): Peer A opens 500123456/123456 + post-anchor 120000 increment.
    $opening1At=$first.AddDays(4).AddMinutes(16)
    $opening1Next=$opening1At.AddMinutes(10)
    Write-SessionFile "$tmp\peer\home\sessions" 'peer-a-1' 'sid-peer-a-a' $first.AddDays(4).AddMinutes(10) @(
        (New-TokenEvent $opening1At 500123456 123456 40),
        (New-TokenEvent $opening1Next 500243456 120000 40)
    )
    $upOpening1=Invoke-PeerUpload $peerExe "$tmp\peer\home" $first.AddDays(4).AddMinutes(35)
    $peerOpening1=Wrap-PeerV3 $upOpening1.snapshot $first.AddDays(4).AddMinutes(35)
    $wireOpening1=$script:lastWrapWire
    $tokOpening1=[long](($peerOpening1.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum)
    if ($tokOpening1 -ne 243456 -or !$peerOpening1.ContainsKey('gapEvidence')) {
        throw "W2 post-anchor increment mismatch: tokens=$tokOpening1 evidence=$($peerOpening1.ContainsKey('gapEvidence'))"
    }
    $afterOpening1=Run-OwnerCycle $ownerRoot $first.AddDays(4).AddMinutes(35) $peerOpening1 4
    $openingMember=$afterOpening1.Status.members | Where-Object { $_.memberId -eq 'peer-a' }
    if ($afterOpening1.Book.Days.Count -ne 4 -or $afterOpening1.Book.SuspendedDays.Count -ne 0 -or
        $afterOpening1.Book.Holdouts.Count -ne 2 -or $afterOpening1.Book.SuspendedHoldouts.Count -ne 0 -or
        $afterOpening1.Status.estimateAccuracy.status -ne 'current' -or
        !$openingMember.gapBefore -or $openingMember.ContainsKey('gapTraining') -or $openingMember.ContainsKey('gapValidation')) {
        throw "W2 Peer A first initial balance broke proven samples or strict gapBefore"
    }
    # Second unrelated initial balance on Day 4 +46m: previously proven samples MUST still survive.
    $opening2At=$first.AddDays(4).AddMinutes(46)
    Write-SessionFile "$tmp\peer\home\sessions" 'peer-a-2' 'sid-peer-a-b' $first.AddDays(4).AddMinutes(40) @(
        (New-TokenEvent $opening2At 880000000 50000 40)
    )
    $upOpening2=Invoke-PeerUpload $peerExe "$tmp\peer\home" $first.AddDays(4).AddMinutes(55)
    $peerOpening2=Wrap-PeerV3 $upOpening2.snapshot $first.AddDays(4).AddMinutes(55)
    if (!$peerOpening2.ContainsKey('gapEvidence') -or $peerOpening2.gapEvidence.initialSlots.Count -ne 2 -or
        [long]$peerOpening2.gapEvidence.initialSlots[1] -ne [long]$peerOpening2.gapInfo.openUntil) {
        throw 'W2 second initial balance did not preserve both ascending initialSlots'
    }
    $afterOpening2=Run-OwnerCycle $ownerRoot $first.AddDays(4).AddMinutes(55) $peerOpening2 4
    if ($afterOpening2.Book.Days.Count -ne 4 -or $afterOpening2.Book.SuspendedDays.Count -ne 0 -or
        $afterOpening2.Book.Holdouts.Count -ne 2 -or $afterOpening2.Status.estimateAccuracy.status -ne 'current') {
        throw 'W2 second unrelated initial balance wiped proven samples'
    }
    # Cross-version check: unmodified v3.7.5 receiver accepts our new v3 envelope without throwing,
    # and our receiver treats a legacy v3.7.5 snapshot (openUntil without gapEvidence) conservatively.
    if ($previousExe -and (Test-Path -LiteralPath $previousExe)) {
        $prevAsm=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($previousExe))
        $prevSync=$prevAsm.GetType('CodexNativeQuotaPatch').GetNestedType('UsageSync','NonPublic')
        $prevPeer=$prevSync.GetMethod('Decrypt',$flags).Invoke($null,@($wireOpening1.blob,$wireKey,'grp','peer-a',$acctHash))
        [void]$prevSync.GetMethod('AttachPaid',$flags).Invoke($null,@($prevPeer,$wireOpening1.blob,$wireOpening1.paidBlob,$wireKey,'grp','peer-a'))
        if (!$prevPeer.ContainsKey('gapInfo') -or [long]$prevPeer.gapInfo.openUntil -ne [long]$peerOpening1.gapInfo.openUntil) {
            throw 'Previous v3.7.5 receiver failed to validate new envelope with gapEvidence'
        }
    }
    $legacyNoEv=$codec.DeserializeObject($codec.Serialize($peerOpening1))
    [void]$legacyNoEv.Remove('gapEvidence')
    $legacyNoEv['scanBinding']='legacy-no-ev'
    $legacyRun=Run-OwnerCycle $ownerRoot $first.AddDays(4).AddMinutes(56) $legacyNoEv 4
    if ($legacyRun.Book.Days.Count -ne 0 -or $legacyRun.Book.SuspendedDays.Count -ne 4 -or
        $legacyRun.Book.Holdouts.Count -ne 0 -or $legacyRun.Status.estimateAccuracy.status -ne 'historical') {
        throw "W2 legacy snapshot without gapEvidence must conservatively suspend all 4 Days and 2 Holdouts"
    }
    # Restore peerOpening2 -> proven samples reinstate cleanly!
    $reinstated=Run-OwnerCycle $ownerRoot $first.AddDays(4).AddMinutes(57) $peerOpening2 4
    if ($reinstated.Book.Days.Count -ne 4 -or $reinstated.Book.Holdouts.Count -ne 2 -or
        $reinstated.Status.estimateAccuracy.status -ne 'current') {
        throw 'W2 proven samples did not reinstate after restoring valid gapEvidence'
    }

    # W3: Explicit hard gaps beneath openUntil (Day 1 bounded range + Day 2 SOURCE_UNCONFIRMED slot)
    # MUST NOT fold in LocalUsage.cs or CompactGapInfo and MUST suspend Days 1 & 2 while keeping Day 0 & Day 3!
    $d1At=$first.AddDays(1).AddHours(2)
    Write-SessionFile "$tmp\peer\home\sessions" 'd1-early' 'sid-d1-bnd' $d1At @(
        (New-TokenEvent $d1At.AddMinutes(1) 100 100 10)
    )
    Write-SessionFile "$tmp\peer\home\sessions" 'd1-late' 'sid-d1-bnd' $d1At @(
        (New-TokenEvent $d1At.AddMinutes(11) 250 50 10)
    )
    $d2At=$first.AddDays(2).AddHours(2).AddMinutes(2)
    Write-SessionFile "$tmp\peer\home\sessions" 'd2-src' 'sid-d2-src' $d2At @(
        (New-TokenEvent $d2At 40 40 20 $false)
    )
    $upMixed=Invoke-PeerUpload $peerExe "$tmp\peer\home" $first.AddDays(4).AddMinutes(58)
    $peerMixed=Wrap-PeerV3 $upMixed.snapshot $first.AddDays(4).AddMinutes(58)
    if (!$peerMixed.gapInfo.ContainsKey('openUntil') -or !$peerMixed.gapInfo.ContainsKey('ranges') -or
        !$peerMixed.gapInfo.ContainsKey('slots') -or !$peerMixed.ContainsKey('gapEvidence')) {
        throw "W3 Worker dropped ranges or slots under openUntil: keys=$($peerMixed.gapInfo.Keys -join ',')"
    }
    $compMixed=$compactFn.Invoke($null,@($peerMixed))
    if (!$compMixed.ContainsKey('openUntil') -or !$compMixed.ContainsKey('ranges') -or !$compMixed.ContainsKey('slots')) {
        throw "W3 CompactGapInfo folded ranges or slots under openUntil: keys=$($compMixed.Keys -join ',')"
    }
    $mixedRun=Run-OwnerCycle $ownerRoot $first.AddDays(4).AddMinutes(58) $peerMixed 4
    $mixedOpening=$mixedRun.Status.members | Where-Object { $_.memberId -eq 'peer-a' }
    if ($mixedRun.Book.Days.Count -ne 2 -or $mixedRun.Book.SuspendedDays.Count -ne 2 -or
        [int]$mixedOpening.gapTraining -lt 2) {
        throw "W3 hard gaps under openUntil must suspend Days 1 & 2 while keeping Days 0 & 3 (active=$($mixedRun.Book.Days.Count) susp=$($mixedRun.Book.SuspendedDays.Count))"
    }

    # W4: Disqualifying open gaps MUST NOT emit gapEvidence, and hash/binding MUST change when evidence drops.
    $w4Cases=@('missing-last','counter-reset','unconfirmed-src','mixed-api','malformed-prefix')
    $w4HashClean=$null; $w4BindClean=$null
    foreach ($caseName in @('clean')+$w4Cases) {
        $cDir=Join-Path $tmp ("w4-$caseName")
        $null=New-Item -ItemType Directory -Path "$cDir\home\sessions","$cDir\account-usage-history\$acctHash" -Force
        Copy-Item -LiteralPath "$tmp\peer\home\auth.json" -Destination "$cDir\home\auth.json"
        Copy-Item -Path "$peerHist\*" -Destination "$cDir\account-usage-history\$acctHash"
        $cExe=(Copy-Item -LiteralPath $exe -Destination $cDir -PassThru).FullName
        $t0=$first.AddDays(3).AddHours(1).AddMinutes(16)
        switch ($caseName) {
            'clean' {
                Write-SessionFile "$cDir\home\sessions" 'ev' 'sid-c' $first.AddDays(3) @((New-TokenEvent $t0 500123456 123456 30))
            }
            'missing-last' {
                Write-SessionFile "$cDir\home\sessions" 'ev' 'sid-c' $first.AddDays(3) @((New-TokenEvent $t0 500123456 -1 30))
            }
            'counter-reset' {
                Write-SessionFile "$cDir\home\sessions" 'ev' 'sid-c' $first.AddDays(3) @(
                    (New-TokenEvent $t0.AddMinutes(-5) 500 500 30),
                    (New-TokenEvent $t0 200 100 30)
                )
            }
            'unconfirmed-src' {
                Write-SessionFile "$cDir\home\sessions" 'ev' 'sid-c' $first.AddDays(3) @((New-TokenEvent $t0 500123456 123456 30 $false))
            }
            'mixed-api' {
                Write-SessionFile "$cDir\home\sessions" 'ev-api' 'sid-c' $first.AddDays(3) @((New-TokenEvent $t0.AddMinutes(-2) 50 50 30 $true 'api'))
                Write-SessionFile "$cDir\home\sessions" 'ev' 'sid-c' $first.AddDays(3) @((New-TokenEvent $t0 500123456 123456 30 $true 'pro'))
            }
            'malformed-prefix' {
                Write-SessionFile "$cDir\home\sessions" 'ev' 'sid-c' $first.AddDays(3) @(
                    ('{"timestamp":"'+$t0.AddMinutes(-1).ToString('o')+'","type":"event_msg","payload":{"type":"token_count",BROKEN'),
                    (New-TokenEvent $t0 500123456 123456 30)
                )
            }
        }
        $up=Invoke-PeerUpload $cExe "$cDir\home" $first.AddDays(3).AddHours(2)
        $p=Wrap-PeerV3 $up.snapshot $first.AddDays(3).AddHours(2)
        if ($caseName -eq 'clean') {
            if (!$p.ContainsKey('gapEvidence')) { throw 'W4 clean control missing gapEvidence' }
            $w4HashClean=$up.hash
            $w4BindClean=$p.scanBinding
        } else {
            if ($p.ContainsKey('gapEvidence') -or !$p.ContainsKey('gapInfo') -or !$p.gapInfo.ContainsKey('openUntil')) {
                throw "W4 case $caseName must stay hard openUntil without gapEvidence (hasEv=$($p.ContainsKey('gapEvidence')))"
            }
            if ($up.hash -eq $w4HashClean -or $p.scanBinding -eq $w4BindClean) {
                throw "W4 case $caseName did not change hash or scanBinding when gapEvidence disappeared"
            }
        }
    }

    # W5: Later proof arrival clears gap + overflow compaction/degradation + tampered gapEvidence rejection.
    $w5Dir=Join-Path $tmp 'w5'
    $null=New-Item -ItemType Directory -Path "$w5Dir\home\sessions","$w5Dir\account-usage-history\$acctHash" -Force
    Copy-Item -LiteralPath "$tmp\peer\home\auth.json" -Destination "$w5Dir\home\auth.json"
    Copy-Item -Path "$peerHist\*" -Destination "$w5Dir\account-usage-history\$acctHash"
    $w5Exe=(Copy-Item -LiteralPath $exe -Destination $w5Dir -PassThru).FullName
    Write-SessionFile "$w5Dir\home\sessions" 'peer-a-tail' 'sid-peer-a-rec' $first.AddDays(3) @((New-TokenEvent $openingAt 500123456 123456 30))
    $w5Before=Wrap-PeerV3 (Invoke-PeerUpload $w5Exe "$w5Dir\home" $first.AddDays(3).AddHours(2)).snapshot $first.AddDays(3).AddHours(2)
    if (!$w5Before.ContainsKey('gapEvidence')) { throw 'W5 initial state missing gapEvidence' }
    Write-SessionFile "$w5Dir\home\sessions" 'peer-a-head' 'sid-peer-a-rec' $first.AddDays(3) @((New-TokenEvent $openingAt.AddMinutes(-5) 500000000 500000000 30))
    $w5After=Wrap-PeerV3 (Invoke-PeerUpload $w5Exe "$w5Dir\home" $first.AddDays(3).AddHours(2)).snapshot $first.AddDays(3).AddHours(2)
    $w5Tok=[long](($w5After.buckets | ForEach-Object { $_[2] } | Measure-Object -Sum).Sum)
    if ($w5After.partialDays.Count -ne 0 -or $w5After.ContainsKey('gapInfo') -or $w5After.ContainsKey('gapEvidence') -or $w5Tok -ne 500123456) {
        throw "W5 later predecessor arrival did not clear gap cleanly (partial=$($w5After.partialDays.Count) tok=$w5Tok)"
    }
    # Compaction & overflow degradation:
    # (5a) Compactable overflow with gapSlots + gapInfo + gapEvidence keeps unique slot/range under openUntil AND gapEvidence.
    $baseSlot=[long]([Math]::Floor($first.AddDays(4).AddMinutes(30).ToUnixTimeSeconds()/300)*300)
    $dayStartSlot=$baseSlot - (($baseSlot % 86400L + 86400L) % 86400L)
    $allDays=[object[]](0..90 | ForEach-Object { $first.AddDays(4).AddDays($_-90).UtcDateTime.ToString('yyyy-MM-dd') })
    $rng=New-Object Random(12345)
    $alpha='abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
    $padList=New-Object System.Collections.Generic.List[object]
    for ($mi=0; $mi -lt 6950; $mi++) {
        $ch=New-Object char[] 70
        for ($mk=0; $mk -lt 70; $mk++) { $ch[$mk]=$alpha[$rng.Next($alpha.Length)] }
        $padList.Add('m' + $mi + '.' + (-join $ch))
    }
    $ovCompact=$codec.DeserializeObject('{"buckets":[]}')
    $ovCompact['models']=$padList.GetRange(0,6200).ToArray()
    $ovCompact['partialDays']=$allDays
    $bulkSlots=New-Object System.Collections.Generic.List[long]
    for ($s=$baseSlot - 25000*300L; $s -lt $dayStartSlot; $s += 300L) { $bulkSlots.Add($s) }
    for ($s=$dayStartSlot; $s -le $baseSlot; $s += 300L) { $bulkSlots.Add($s) }
    $ovCompact['gapSlots']=$bulkSlots.ToArray()
    $ovGapInfo=$codec.DeserializeObject('{"v":1}')
    $ovGapInfo['openUntil']=$baseSlot
    $ovGapInfo['slots']=[long[]]@($baseSlot - 86400L*2)
    $ovCompact['gapInfo']=$ovGapInfo
    $ovGapEv=$codec.DeserializeObject('{"v":1}')
    $ovGapEv['initialSlots']=[long[]]@($baseSlot)
    $ovCompact['gapEvidence']=$ovGapEv
    $ovRecv=Wrap-PeerV3 $ovCompact $first.AddDays(4).AddMinutes(45)
    if (!$ovRecv.ContainsKey('gapInfo') -or !$ovRecv.ContainsKey('gapEvidence') -or
        $ovRecv.ContainsKey('gapSlots') -or !$ovRecv.gapInfo.ContainsKey('ranges') -or
        [long]$ovRecv.gapInfo.openUntil -ne $baseSlot) {
        throw "W5a compactable overflow did not compact gapSlots while preserving ranges and gapEvidence (keys=$($ovRecv.gapInfo.Keys -join ','))"
    }
    # (5b) Uncompactable overflow: drops gapEvidence FIRST while preserving hard gapInfo!
    $initPad=New-Object System.Collections.Generic.List[long]
    for ($k=511; $k -ge 0; $k--) { $initPad.Add($baseSlot - $k*3*300L) }
    $ovDegrade=$codec.DeserializeObject('{"buckets":[]}')
    $ovDegrade['models']=$padList.GetRange(0,6902).ToArray()
    $ovDegrade['partialDays']=$allDays
    $ovDegInfo=$codec.DeserializeObject('{"v":1}')
    $ovDegInfo['openUntil']=$baseSlot
    $ovDegrade['gapInfo']=$ovDegInfo
    $ovDegEv=$codec.DeserializeObject('{"v":1}')
    $ovDegEv['initialSlots']=$initPad.ToArray()
    $ovDegrade['gapEvidence']=$ovDegEv
    $ovDegRecv=Wrap-PeerV3 $ovDegrade $first.AddDays(4).AddMinutes(45)
    if ($ovDegRecv.ContainsKey('gapEvidence') -or !$ovDegRecv.ContainsKey('gapInfo') -or
        [long]$ovDegRecv.gapInfo.openUntil -ne $baseSlot) {
        throw "W5b uncompactable overflow must drop gapEvidence first while preserving conservative gapInfo (hasEv=$($ovDegRecv.ContainsKey('gapEvidence')) hasInfo=$($ovDegRecv.ContainsKey('gapInfo')))"
    }
    # (5c) Tampered gapEvidence rejected by AttachPaid with InvalidDataException.
    $encFn=$sync.GetMethod('Encrypt',$flags)
    $attachFn=$sync.GetMethod('AttachPaid',$flags)
    $coreGood=$codec.DeserializeObject('{"format":"codex-bar-sync","v":3,"accountHash":"'+$acctHash+'","memberId":"peer-a","nickname":"Peer A","bucketSeconds":300,"updatedAt":'+$first.AddDays(4).AddMinutes(45).ToUnixTimeSeconds()+',"retentionDays":90,"models":[],"buckets":[],"partialDays":[]}')
    $coreGood['partialDays']=$allDays
    $coreBlob=$encFn.Invoke($null,@($codec.Serialize($coreGood),$wireKey,'grp','peer-a'))
    $snapHash=[Convert]::ToBase64String([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($coreBlob))).Replace('+','-').Replace('/','_').TrimEnd('=')
    $badEvidences=@(
        @{v=2;initialSlots=@($baseSlot)},
        @{v=1;initialSlots=@($baseSlot);extra=1},
        @{v=1;initialSlots=@(($baseSlot - 300L))},
        @{v=1;initialSlots=@($baseSlot);hardOpenUntil=$baseSlot},
        @{v=1;initialSlots=@($baseSlot,$baseSlot)},
        @{v=1;initialSlots=@(($baseSlot + 300L),$baseSlot)},
        @{v=1;initialSlots=@()}
    )
    foreach ($badEv in $badEvidences) {
        $extraBad=@{snapshot=$snapHash;ranges=@();identityOnly=$true;gapInfo=@{v=1;openUntil=$baseSlot};gapEvidence=$badEv}
        $badPaidBlob=$encFn.Invoke($null,@([string]($extraBad | ConvertTo-Json -Depth 6 -Compress),$wireKey,'grp','peer-a'))
        $peerObj=$sync.GetMethod('Decrypt',$flags).Invoke($null,@($coreBlob,$wireKey,'grp','peer-a',$acctHash))
        $threw=$false
        try { [void]$attachFn.Invoke($null,@($peerObj,$coreBlob,$badPaidBlob,$wireKey,'grp','peer-a')) }
        catch [System.Management.Automation.MethodInvocationException] {
            if ($_.Exception.GetBaseException() -is [IO.InvalidDataException]) { $threw=$true } else { throw }
        }
        if (!$threw) { throw "W5c tampered gapEvidence was not rejected: $($badEv | ConvertTo-Json -Compress)" }
    }
    Write-Host 'Worker initial-balance evidence, hard-gap preservation, compaction degradation and tampered rejection passed'
}
function Test-WorkerForkInheritanceAndRecovery([string]$tmp) {
    # End-to-end real packaged --usage-worker + v3 envelope + Rule 17->18 + RollingCalibration recovery regressions.
    $null=New-Item -ItemType Directory -Path "$tmp\base" -Force
    $model='gpt-6-astra'
    $now=[DateTimeOffset]::Now
    $todayStart=New-Object DateTimeOffset($now.Date)
    $cycleStart=$todayStart.AddDays(-4).ToUniversalTime()
    $cycleReset=$cycleStart.AddDays(7).ToUnixTimeSeconds()
    $closedStart=$cycleStart.AddDays(-7)
    $closedReset=$cycleStart.ToUnixTimeSeconds()
    $identity='anon-fork-acct-a'
    $identityB='anon-fork-acct-b'
    $acctKey=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@($identity))
    $acctHash=$acctKey.Replace('+','-').Replace('/','_').TrimEnd('=')
    $acctKeyB=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@($identityB))
    $acctHashB=$acctKeyB.Replace('+','-').Replace('/','_').TrimEnd('=')
    $wireKey=[byte[]](21..52)
    $utf8NoBom=[Text.UTF8Encoding]::new($false)

    function New-AnonTok([long]$inTok,[long]$cacheTok,[long]$outTok,[long]$cw=-1) {
        $m=@{input_tokens=$inTok;cached_input_tokens=$cacheTok;output_tokens=$outTok;total_tokens=($inTok+$outTok);reasoning_output_tokens=0}
        if ($cw -ge 0) { $m['cache_write_input_tokens']=$cw }
        return $m
    }
    function New-AnonCount([DateTimeOffset]$at,$tot,$lst,[bool]$official=$true,[string]$plan='pro',[long]$resAt=0,[int]$usedPct=12) {
        if ($resAt -le 0) { $resAt=$cycleReset }
        $info=@{total_token_usage=$tot}
        if ($null -ne $lst) { $info['last_token_usage']=$lst }
        $payload=@{type='token_count';info=$info}
        if ($official -or $plan -eq 'api') {
            $payload['rate_limits']=@{limit_id='codex';plan_type=$plan;secondary=@{used_percent=$usedPct;window_minutes=10080;resets_at=$resAt}}
        }
        return (@{timestamp=$at.ToString('o');type='event_msg';payload=$payload} | ConvertTo-Json -Depth 8 -Compress)
    }
    function New-AnonMeta([DateTimeOffset]$at,[string]$tid,[string]$sid,[string]$acctId,[string]$provider='openai',[string]$forkedFrom=$null,$historyBase=$null) {
        $p=@{id=$tid;session_id=$sid;model_provider=$provider;timestamp=$at.ToString('o')}
        if ($acctId) { $p['creator_account_id']=$acctId; $p['account_scoped']=$true }
        if ($forkedFrom) { $p['forked_from_id']=$forkedFrom }
        if ($null -ne $historyBase) { $p['history_base']=$historyBase }
        return (@{timestamp=$at.ToString('o');type='session_meta';payload=$p} | ConvertTo-Json -Depth 8 -Compress)
    }
    function New-AnonRec([DateTimeOffset]$at,[string]$tid,[string]$sid,[string]$rt,[string]$resp,$usage) {
        return (@{timestamp=$at.ToString('o');type='token_usage_record';payload=@{thread_id=$tid;session_id=$sid;root_turn_id=$rt;turn_id=$rt;response_id=$resp;model=$model;usage=$usage}} | ConvertTo-Json -Depth 8 -Compress)
    }
    function Seed-CaseDir([string]$name,[switch]$WithBreak,[switch]$WithAccountB) {
        $cDir=Join-Path $tmp $name
        $null=New-Item -ItemType Directory -Path "$cDir\home\sessions","$cDir\account-usage-history\$acctHash" -Force
        [void](Copy-Item -LiteralPath $exe -Destination $cDir -PassThru)
        [IO.File]::WriteAllText("$cDir\home\auth.json",('{"tokens":{"account_id":"'+$identity+'","access_token":"anon-tok"}}'),$utf8NoBom)
        $hist="$cDir\account-usage-history\$acctHash"
        for ($d=-1; $d -le 5; $d++) {
            $dayAt=$cycleStart.AddDays($d)
            for ($h=0; $h -le 20; $h += 4) {
                $t=$dayAt.AddHours($h)
                $seg=if ($WithBreak -and $t -ge $cycleStart.AddDays(3).AddHours(2)) { 'anon-seg-2' } else { 'anon-seg-1' }
                $line=(@{at=$t.ToString('o');used=12;reset=$cycleReset;segment=$seg} | ConvertTo-Json -Compress)
                [IO.File]::AppendAllText("$hist\$($t.UtcDateTime.ToString('yyyy-MM-dd')).jsonl",$line+[char]10,$utf8NoBom)
            }
        }
        if ($WithBreak -or $WithAccountB) {
            # Bracket day3Anchor (h=1) before h=2 and day3Child (h=3:10) after h=2 so the break / account B sits strictly between them.
            foreach ($pair in @(@($cycleStart.AddDays(3).AddHours(1).AddMinutes(30),'anon-seg-1'),@($cycleStart.AddDays(3).AddHours(2).AddMinutes(30),$(if ($WithBreak) { 'anon-seg-2' } else { 'anon-seg-1' })))) {
                $t=$pair[0]
                $line=(@{at=$t.ToString('o');used=12;reset=$cycleReset;segment=$pair[1]} | ConvertTo-Json -Compress)
                [IO.File]::AppendAllText("$hist\$($t.UtcDateTime.ToString('yyyy-MM-dd')).jsonl",$line+[char]10,$utf8NoBom)
            }
        }
        if ($WithAccountB) {
            $histB=New-Item -ItemType Directory -Path "$cDir\account-usage-history\$acctHashB" -Force
            $tb=$cycleStart.AddDays(3).AddHours(2)
            $resB=$cycleReset + 3600
            $lineB=(@{at=$tb.ToString('o');used=15;reset=$resB;segment='anon-seg-b'} | ConvertTo-Json -Compress)
            [IO.File]::AppendAllText("$histB\$($tb.UtcDateTime.ToString('yyyy-MM-dd')).jsonl",$lineB+[char]10,$utf8NoBom)
        }
        return $cDir
    }
    function Run-CaseUpload([string]$cDir,[DateTimeOffset]$at) {
        $cExe=Join-Path $cDir (Split-Path -Leaf $exe)
        $psi=[Diagnostics.ProcessStartInfo]::new($cExe,'--usage-worker')
        $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
        $psi.RedirectStandardInput=$true; $psi.RedirectStandardOutput=$true
        $psi.EnvironmentVariables['CODEX_HOME']="$cDir\home"
        $p=[Diagnostics.Process]::Start($psi)
        try {
            $req=@{kind='upload';key=$acctKey;at=$at.UtcTicks;ledger=$true}
            $p.StandardInput.WriteLine(($req | ConvertTo-Json -Depth 6 -Compress))
            $p.StandardInput.WriteLine('-'); $p.StandardInput.WriteLine('-'); $p.StandardInput.Close()
            $rd=$p.StandardOutput.ReadToEndAsync()
            if (!$p.WaitForExit(15000)) { $p.Kill(); throw "worker timeout in $cDir" }
            $lines=$rd.Result -split '\r?\n'
            if ($p.ExitCode -ne 0) { throw "worker exited $($p.ExitCode) in $cDir" }
            return $codec.DeserializeObject($lines[0])
        } finally { $p.Dispose() }
    }
    function Wrap-ForkV3($snap,[DateTimeOffset]$at,[string]$prevHash=$null) {
        $copy=$codec.DeserializeObject($codec.Serialize($snap))
        $copy['format']='codex-bar-sync'; $copy['v']=3; $copy['accountHash']=$acctHash
        $copy['memberId']='peer-f'; $copy['nickname']='Peer F'; $copy['bucketSeconds']=300; $copy['retentionDays']=90
        $wire=$sync.GetMethod('UploadBody',$flags).Invoke($null,@($copy,$at.ToUnixTimeSeconds(),$wireKey,'grp-f','peer-f',$prevHash,$false))
        if ($null -eq $wire) { return @{ Wire=$null; Peer=$null } }
        $peer=$sync.GetMethod('Decrypt',$flags).Invoke($null,@($wire.blob,$wireKey,'grp-f','peer-f',$acctHash))
        [void]$sync.GetMethod('AttachPaid',$flags).Invoke($null,@($peer,$wire.blob,$wire.paidBlob,$wireKey,'grp-f','peer-f'))
        $peer['relayUpdatedAt']=$at.ToUniversalTime().ToString('o')
        $peer['scanBinding']=[Convert]::ToBase64String([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($wire.blob+'|'+$wire.paidBlob))).Replace('+','-').Replace('/','_').TrimEnd('=')
        return @{ Wire=$wire; Peer=$peer }
    }
    function Sum-BucketTokens($peer) {
        if (!$peer.buckets -or $peer.buckets.Count -eq 0) { return 0L }
        return [long](($peer.buckets | ForEach-Object { [long]$_[2] + [long]$_[6] } | Measure-Object -Sum).Sum)
    }

    $day1=$cycleStart.AddDays(1).AddHours(2).AddMinutes(2)
    $day2Check=$cycleStart.AddDays(2).AddHours(2)
    $day3Anchor=$cycleStart.AddDays(3).AddHours(1)
    $day3Fork=$cycleStart.AddDays(3).AddHours(3)
    $day3Child=$cycleStart.AddDays(3).AddHours(3).AddMinutes(10)
    $day3Post1=$cycleStart.AddDays(3).AddHours(3).AddMinutes(30)
    $day3Post2=$cycleStart.AddDays(3).AddHours(4)
    $scanAt=$cycleStart.AddDays(3).AddHours(6)
    $day1Slot=[long]([Math]::Floor($day1.ToUnixTimeSeconds()/300)*300)
    $childSlot=[long]([Math]::Floor($day3Child.ToUnixTimeSeconds()/300)*300)
    $missingFn=$sync.GetMethod('MissingUsage',$flags)

    # F1a: Real structure — ancestor pre-fork UnknownOrigin + compacted + official anchor P + post-fork parent independent activity + child fork C=P+L.
    $f1a=Seed-CaseDir 'f1a'
    $pLines=@(
        (New-AnonMeta $day1.AddMinutes(-10) 'th-parent-a' 'th-parent-a' $identity),
        (New-AnonCount $day1.AddMinutes(-5) (New-AnonTok 100000 40000 2000) (New-AnonTok 100000 40000 2000) $true),
        (New-AnonRec $day1 'th-parent-a' 'th-parent-a' 'pt-u1' 'pr-u1' (New-AnonTok 25000 6000 500)),
        (@{timestamp=$day1.AddMilliseconds(5).ToString('o');type='compacted';payload=@{}} | ConvertTo-Json -Depth 4 -Compress),
        (New-AnonCount $day1.AddMilliseconds(25) (New-AnonTok 100000 40000 2000) (New-AnonTok 0 0 0) $false),
        (New-AnonCount $day3Anchor (New-AnonTok 200000 120000 4000) (New-AnonTok 100000 80000 2000) $true)
    )
    $pPrefix=($pLines -join "`n") + "`n"
    $pPrefixBytes=[Text.Encoding]::UTF8.GetByteCount($pPrefix)
    $pPost=@(
        (New-AnonCount $day3Post1 (New-AnonTok 204000 121000 4100) (New-AnonTok 4000 1000 100) $true),
        (New-AnonCount $day3Post2 (New-AnonTok 208000 122000 4200) (New-AnonTok 4000 1000 100) $true)
    )
    [IO.File]::WriteAllText("$f1a\home\sessions\parent.jsonl",$pPrefix+($pPost -join "`n")+"`n",$utf8NoBom)
    $cLines=@(
        (New-AnonMeta $day3Fork 'th-child-a' 'th-child-a' $identity 'openai' 'th-parent-a' @{thread_id='th-parent-a';end_ordinal_exclusive=$pLines.Count;end_byte_offset=$pPrefixBytes}),
        (@{timestamp=$day3Child.AddSeconds(-30).ToString('o');type='event_msg';payload=@{type='task_started';root_turn_id='ct-1';turn_id='ct-1'}} | ConvertTo-Json -Depth 6 -Compress),
        (@{timestamp=$day3Child.AddSeconds(-25).ToString('o');type='turn_context';payload=@{root_turn_id='ct-1';turn_id='ct-1';model=$model}} | ConvertTo-Json -Depth 6 -Compress),
        (New-AnonRec $day3Child.AddMilliseconds(-10) 'th-child-a' 'th-child-a' 'ct-1' 'cr-1' (New-AnonTok 12000 3000 500)),
        (New-AnonCount $day3Child (New-AnonTok 212000 123000 4500) (New-AnonTok 12000 3000 500) $true),
        (@{timestamp=$day3Child.AddMilliseconds(20).ToString('o');type='event_msg';payload=@{type='task_complete';root_turn_id='ct-1';turn_id='ct-1'}} | ConvertTo-Json -Depth 6 -Compress)
    )
    [IO.File]::WriteAllText("$f1a\home\sessions\child.jsonl",($cLines -join "`n")+"`n",$utf8NoBom)
    $up1a=Run-CaseUpload $f1a $scanAt
    $recv1a=(Wrap-ForkV3 $up1a.snapshot $scanAt).Peer
    $tok1a=Sum-BucketTokens $recv1a
    # Parent official: 102000 + 102000 + 4100 + 4100 = 212200; Child L: 12500 -> total 224700 (UnknownOrigin 25500 NOT attributed, P NOT double-counted!)
    if ($tok1a -ne 224700 -or $recv1a.partialDays.Count -ne 1 -or !$recv1a.ContainsKey('gapInfo') -or
        $recv1a.gapInfo.ContainsKey('openUntil') -or $recv1a.ContainsKey('gapEvidence') -or
        $recv1a.gapInfo.slots.Count -ne 1 -or [long]$recv1a.gapInfo.slots[0] -ne $day1Slot) {
        throw "F1a unexpected result: tokens=$tok1a partial=$($recv1a.partialDays.Count) open=$($recv1a.gapInfo.ContainsKey('openUntil')) slots=$($recv1a.gapInfo.slots -join ',')"
    }
    $g1a=$sync.GetMethod('CalibrationGaps',$flags).Invoke($null,@($codec.DeserializeObject('{}')))
    $sync.GetMethod('AddPeerGaps',$flags).Invoke($null,@($recv1a,$g1a))
    if (!$missingFn.Invoke($null,@($g1a,$day1.AddSeconds(-5).UtcTicks,$day1.AddSeconds(5).UtcTicks)) -or
        $missingFn.Invoke($null,@($g1a,$day2Check.UtcTicks,$day2Check.AddMinutes(5).UtcTicks))) {
        throw 'F1a must protect Day 1 UnknownOrigin 5-min slot while leaving Day 2 unblocked'
    }

    # A copy of the child's first reading is not its predecessor. Conflicting
    # copies cannot be downgraded to an ordinary initial balance.
    $otherChild="$f1a\home\sessions\child-copy.jsonl"
    Copy-Item -LiteralPath "$f1a\home\sessions\child.jsonl" -Destination $otherChild
    $matching=(Wrap-ForkV3 (Run-CaseUpload $f1a $scanAt).snapshot $scanAt).Peer
    if ((Sum-BucketTokens $matching) -ne $tok1a -or $matching.gapInfo.ContainsKey('openUntil') -or
        $matching.ContainsKey('gapEvidence') -or $matching.gapInfo.slots.Count -ne 1 -or [long]$matching.gapInfo.slots[0] -ne $day1Slot) {
        throw 'F1a duplicate child changed the inherited counter or the protected slots'
    }
    $badCopy=$cLines.Clone()
    $badCopy[0]=New-AnonMeta $day3Fork 'th-child-a' 'th-child-a' $identity 'openai' 'th-parent-a' @{
        thread_id='th-parent-a';end_ordinal_exclusive=$pLines.Count;end_byte_offset=$pPrefixBytes+1
    }
    [IO.File]::WriteAllText($otherChild,($badCopy -join "`n")+"`n",$utf8NoBom)
    $conflicting=(Wrap-ForkV3 (Run-CaseUpload $f1a $scanAt).snapshot $scanAt).Peer
    if ([long]$conflicting.gapInfo.openUntil -ne $childSlot -or $conflicting.ContainsKey('gapEvidence') -or
        (Sum-BucketTokens $conflicting) -ne $tok1a) {
        throw 'F1a conflicting child copies did not retain hard protection and exactly one charge'
    }
    $differentId=Seed-CaseDir 'f1a-response'
    Copy-Item -LiteralPath "$f1a\home\sessions\parent.jsonl","$f1a\home\sessions\child.jsonl" -Destination "$differentId\home\sessions"
    [IO.File]::WriteAllText("$differentId\home\sessions\other.jsonl",(($cLines -join "`n").Replace('cr-1','cr-2')+"`n"),$utf8NoBom)
    $differentResponse=(Wrap-ForkV3 (Run-CaseUpload $differentId $scanAt).snapshot $scanAt).Peer
    if ([long]$differentResponse.gapInfo.openUntil -ne $childSlot -or $differentResponse.ContainsKey('gapEvidence')) {
        throw 'F1a equal child counters with different response IDs were treated as the same request'
    }

    # F1b: Turn-bracketed compaction UnknownOrigin on ancestor follows existing turn-authentication rule (no Day 1 gap, no Day 3 open gap).
    $f1b=Seed-CaseDir 'f1b'
    $pbLines=@(
        (New-AnonMeta $day1.AddMinutes(-10) 'th-parent-b' 'th-parent-b' $identity),
        (@{timestamp=$day1.AddMinutes(-6).ToString('o');type='event_msg';payload=@{type='task_started';root_turn_id='pt-b';turn_id='pt-b'}} | ConvertTo-Json -Depth 6 -Compress),
        (New-AnonCount $day1.AddMinutes(-5) (New-AnonTok 100000 40000 2000) (New-AnonTok 100000 40000 2000) $true),
        (New-AnonRec $day1 'th-parent-b' 'th-parent-b' 'pt-b' 'pr-b-comp' (New-AnonTok 25000 6000 500)),
        (@{timestamp=$day1.AddMilliseconds(5).ToString('o');type='compacted';payload=@{}} | ConvertTo-Json -Depth 4 -Compress),
        (New-AnonCount $day1.AddMilliseconds(25) (New-AnonTok 100000 40000 2000) (New-AnonTok 0 0 0) $false),
        (New-AnonCount $day1.AddMinutes(2) (New-AnonTok 150000 80000 3000) (New-AnonTok 50000 40000 1000) $true),
        (@{timestamp=$day1.AddMinutes(3).ToString('o');type='event_msg';payload=@{type='task_complete';root_turn_id='pt-b';turn_id='pt-b'}} | ConvertTo-Json -Depth 6 -Compress),
        (New-AnonCount $day3Anchor (New-AnonTok 200000 120000 4000) (New-AnonTok 50000 40000 1000) $true)
    )
    $pbPrefix=($pbLines -join "`n") + "`n"
    [IO.File]::WriteAllText("$f1b\home\sessions\parent.jsonl",$pbPrefix+$pPost[0]+"`n",$utf8NoBom)
    $cbLines=@(
        (New-AnonMeta $day3Fork 'th-child-b' 'th-child-b' $identity 'openai' 'th-parent-b' @{thread_id='th-parent-b';end_ordinal_exclusive=$pbLines.Count;end_byte_offset=[Text.Encoding]::UTF8.GetByteCount($pbPrefix)}),
        (New-AnonCount $day3Child (New-AnonTok 212000 123000 4500) (New-AnonTok 12000 3000 500) $true)
    )
    [IO.File]::WriteAllText("$f1b\home\sessions\child.jsonl",($cbLines -join "`n")+"`n",$utf8NoBom)
    $recv1b=(Wrap-ForkV3 (Run-CaseUpload $f1b $scanAt).snapshot $scanAt).Peer
    if ($recv1b.partialDays.Count -ne 0 -or (Sum-BucketTokens $recv1b) -ne 246100) {
        throw "F1b bracketed compaction expected 0 partialDays and 246100 tokens, got partial=$($recv1b.partialDays.Count) tok=$(Sum-BucketTokens $recv1b)"
    }

    # F1c: Ancestor UnknownOrigin catch-up range preserves bounded range; unlocatable Day 1 open stays at Day 1 (never postponed to Day 3).
    $f1cRange=Seed-CaseDir 'f1c-range'
    $prLines=@(
        (New-AnonMeta $day1.AddMinutes(-15) 'th-pr' 'th-pr' $identity),
        (New-AnonCount $day1.AddMinutes(-10) (New-AnonTok 50000 10000 1000) (New-AnonTok 50000 10000 1000) $true),
        (New-AnonCount $day1 (New-AnonTok 120000 50000 2500) (New-AnonTok 10000 2000 200) $false),
        (New-AnonCount $day3Anchor (New-AnonTok 200000 120000 4000) (New-AnonTok 80000 70000 1500) $true)
    )
    $prPrefix=($prLines -join "`n") + "`n"
    [IO.File]::WriteAllText("$f1cRange\home\sessions\parent.jsonl",$prPrefix+$pPost[0]+"`n",$utf8NoBom)
    $crLines=@(
        (New-AnonMeta $day3Fork 'th-cr' 'th-cr' $identity 'openai' 'th-pr' @{thread_id='th-pr';end_ordinal_exclusive=$prLines.Count;end_byte_offset=[Text.Encoding]::UTF8.GetByteCount($prPrefix)}),
        (New-AnonCount $day3Child (New-AnonTok 212000 123000 4500) (New-AnonTok 12000 3000 500) $true)
    )
    [IO.File]::WriteAllText("$f1cRange\home\sessions\child.jsonl",($crLines -join "`n")+"`n",$utf8NoBom)
    $recv1cR=(Wrap-ForkV3 (Run-CaseUpload $f1cRange $scanAt).snapshot $scanAt).Peer
    if ($recv1cR.partialDays.Count -ne 1 -or $recv1cR.gapInfo.ContainsKey('openUntil') -or !$recv1cR.gapInfo.ContainsKey('ranges') -or
        [long]$recv1cR.gapInfo.ranges[0][1] -ne $day1Slot) {
        throw "F1c catch-up UnknownOrigin must preserve bounded range on Day 1 without openUntil"
    }
    $f1cOpen=Seed-CaseDir 'f1c-open'
    $poLines=@(
        (New-AnonMeta $day1.AddMinutes(-15) 'th-po' 'th-po' $identity),
        (New-AnonCount $day1 (New-AnonTok 120000 50000 2500) (New-AnonTok 10000 2000 200) $false),
        (New-AnonCount $day3Anchor (New-AnonTok 200000 120000 4000) (New-AnonTok 80000 70000 1500) $true)
    )
    $poPrefix=($poLines -join "`n") + "`n"
    [IO.File]::WriteAllText("$f1cOpen\home\sessions\parent.jsonl",$poPrefix+$pPost[0]+"`n",$utf8NoBom)
    $coLines=@(
        (New-AnonMeta $day3Fork 'th-co' 'th-co' $identity 'openai' 'th-po' @{thread_id='th-po';end_ordinal_exclusive=$poLines.Count;end_byte_offset=[Text.Encoding]::UTF8.GetByteCount($poPrefix)}),
        (New-AnonCount $day3Child (New-AnonTok 212000 123000 4500) (New-AnonTok 12000 3000 500) $true)
    )
    [IO.File]::WriteAllText("$f1cOpen\home\sessions\child.jsonl",($coLines -join "`n")+"`n",$utf8NoBom)
    $recv1cO=(Wrap-ForkV3 (Run-CaseUpload $f1cOpen $scanAt).snapshot $scanAt).Peer
    if (!$recv1cO.gapInfo.ContainsKey('openUntil') -or [long]$recv1cO.gapInfo.openUntil -ne $day1Slot) {
        throw "F1c unlocatable Day 1 UnknownOrigin must remain open at Day 1 ($day1Slot), got $($recv1cO.gapInfo.openUntil)"
    }

    # F1d: Same-slot protection (ancestor UnknownOrigin in child's 5-min slot; and independent hard gap in child's 5-min slot).
    $f1dSame=Seed-CaseDir 'f1d-same'
    $sameStart=[DateTimeOffset]::FromUnixTimeSeconds($childSlot)
    $psLines=@(
        (New-AnonMeta $sameStart.AddMinutes(-10) 'th-ps' 'th-ps' $identity),
        (New-AnonCount $sameStart.AddSeconds(10) (New-AnonTok 100000 40000 2000) (New-AnonTok 100000 40000 2000) $false),
        (New-AnonCount $sameStart.AddSeconds(30) (New-AnonTok 200000 120000 4000) (New-AnonTok 100000 80000 2000) $true)
    )
    $psPrefix=($psLines -join "`n") + "`n"
    [IO.File]::WriteAllText("$f1dSame\home\sessions\parent.jsonl",$psPrefix,$utf8NoBom)
    $csLines=@(
        (New-AnonMeta $sameStart.AddSeconds(40) 'th-cs' 'th-cs' $identity 'openai' 'th-ps' @{thread_id='th-ps';end_ordinal_exclusive=$psLines.Count;end_byte_offset=[Text.Encoding]::UTF8.GetByteCount($psPrefix)}),
        (New-AnonCount $sameStart.AddSeconds(90) (New-AnonTok 212000 123000 4500) (New-AnonTok 12000 3000 500) $true)
    )
    [IO.File]::WriteAllText("$f1dSame\home\sessions\child.jsonl",($csLines -join "`n")+"`n",$utf8NoBom)
    $recv1dS=(Wrap-ForkV3 (Run-CaseUpload $f1dSame $scanAt).snapshot $scanAt).Peer
    if ($recv1dS.partialDays.Count -ne 1 -or $recv1dS.gapInfo.ContainsKey('openUntil') -or
        $recv1dS.gapInfo.slots.Count -ne 1 -or [long]$recv1dS.gapInfo.slots[0] -ne $childSlot) {
        throw "F1d same-slot ancestor UnknownOrigin must keep 5-min slot $childSlot without 91-day openUntil"
    }
    # Add an independent hard open gap in the exact same 5-min slot -> hard openUntil MUST stay at $childSlot!
    $indLines=@(
        (New-AnonMeta $sameStart.AddSeconds(5) 'th-ind-hard' 'th-ind-hard' $identity),
        (New-AnonCount $sameStart.AddSeconds(100) (New-AnonTok 90000 10000 1000) $null $true)
    )
    [IO.File]::WriteAllText("$f1dSame\home\sessions\ind-hard.jsonl",($indLines -join "`n")+"`n",$utf8NoBom)
    $recv1dH=(Wrap-ForkV3 (Run-CaseUpload $f1dSame $scanAt).snapshot $scanAt).Peer
    if (!$recv1dH.gapInfo.ContainsKey('openUntil') -or [long]$recv1dH.gapInfo.openUntil -ne $childSlot -or $recv1dH.ContainsKey('gapEvidence')) {
        throw "F1d independent same-slot hard gap must keep hard openUntil at $childSlot without gapEvidence"
    }

    # F1e: Post-fork parent independent non-official / malformed activity before child.At MUST NOT pollute child inheritance.
    $f1e=Seed-CaseDir 'f1e'
    $peLines=@(
        (New-AnonMeta $day1 'th-pe' 'th-pe' $identity),
        (New-AnonCount $day3Anchor (New-AnonTok 200000 120000 4000) (New-AnonTok 200000 120000 4000) $true)
    )
    $pePrefix=($peLines -join "`n") + "`n"
    $pePost=New-AnonCount $day3Fork.AddMinutes(2) (New-AnonTok 205000 121000 4100) (New-AnonTok 5000 1000 100) $false
    [IO.File]::WriteAllText("$f1e\home\sessions\parent.jsonl",$pePrefix+$pePost+"`n",$utf8NoBom)
    $ceLines=@(
        (New-AnonMeta $day3Fork 'th-ce' 'th-ce' $identity 'openai' 'th-pe' @{thread_id='th-pe';end_ordinal_exclusive=$peLines.Count;end_byte_offset=[Text.Encoding]::UTF8.GetByteCount($pePrefix)}),
        (New-AnonCount $day3Child (New-AnonTok 212000 123000 4500) (New-AnonTok 12000 3000 500) $true)
    )
    [IO.File]::WriteAllText("$f1e\home\sessions\child.jsonl",($ceLines -join "`n")+"`n",$utf8NoBom)
    $recv1e=(Wrap-ForkV3 (Run-CaseUpload $f1e $scanAt).snapshot $scanAt).Peer
    if ($recv1e.partialDays.Count -ne 1 -or $recv1e.gapInfo.ContainsKey('openUntil')) {
        throw "F1e post-fork parent UnknownOrigin must not create openUntil on child"
    }

    # F2: Negative controls — every disqualifying condition MUST stay hard open gap without gapEvidence!
    $negCases=@('ord-too-small','ord-too-large','byte-too-small','byte-too-large','ord-offset-conflict','no-position',
                'parent-session','parent-api','parent-third','cross-account',
                'counter-mismatch','cw-mismatch','auth-break','intervening-acct-b','dup-response','prefix-corrupt','linear-continuation')
    foreach ($nc in $negCases) {
        $nDir=Seed-CaseDir ("f2-$nc") -WithBreak:($nc -eq 'auth-break') -WithAccountB:($nc -in @('intervening-acct-b','cross-account'))
        $pAcct=if ($nc -eq 'cross-account') { $identityB } else { $identity }
        $pProv=if ($nc -eq 'parent-third') { 'third' } else { 'openai' }
        $pRes=if ($nc -eq 'cross-account') { $cycleReset + 3600 } else { $cycleReset }
        $npLines=@(
            (New-AnonMeta $day1.AddMinutes(-10) 'th-np' 'th-np' $pAcct $pProv),
            (New-AnonCount $day1 (New-AnonTok 100000 40000 2000 500) (New-AnonTok 100000 40000 2000 500) ($nc -eq 'parent-api') $(if ($nc -eq 'parent-api') { 'api' } else { 'pro' }) $pRes),
            (New-AnonCount $day3Anchor (New-AnonTok 200000 120000 4000 1000) (New-AnonTok 100000 80000 2000 500) ($nc -ne 'parent-third') 'pro' $pRes)
        )
        $npPrefix=($npLines -join "`n") + "`n"
        $npBytes=[Text.Encoding]::UTF8.GetByteCount($npPrefix)
        $npPost=New-AnonCount $day3Fork.AddMinutes(-1) (New-AnonTok 204000 121000 4100 1100) (New-AnonTok 4000 1000 100 100) $true 'pro' $pRes
        $npFull=if ($nc -eq 'ord-too-large') { $npPrefix + $npPost + "`n" } else { $npPrefix + $pPost[0] + "`n" }
        [IO.File]::WriteAllText("$nDir\home\sessions\parent.jsonl",$npFull,$utf8NoBom)

        $useOrd=if ($nc -eq 'ord-too-small') { $npLines.Count - 1 } elseif ($nc -in @('ord-too-large','ord-offset-conflict')) { $npLines.Count + 1 } else { $npLines.Count }
        $useBytes=if ($nc -eq 'byte-too-small') { $npBytes - 5 } elseif ($nc -eq 'byte-too-large') { $npBytes + 1 } elseif ($nc -eq 'ord-too-large') { [Text.Encoding]::UTF8.GetByteCount($npFull) } else { $npBytes }
        $cTot=if ($nc -eq 'counter-mismatch') { New-AnonTok 212000 123001 4500 1200 }
              elseif ($nc -eq 'cw-mismatch') { New-AnonTok 212000 123000 4500 5000 }
              else { New-AnonTok 212000 123000 4500 1200 }
        $cLst=New-AnonTok 12000 3000 500 200
        if ($nc -eq 'linear-continuation') {
            # Same thread/session continuation (NOT a fork) with earlier UnknownOrigin -> MUST NOT use fork path!
            $ncLines=@(
                (New-AnonMeta $day3Fork 'th-np' 'th-np' $identity),
                (New-AnonCount $day3Child $cTot $cLst $true)
            )
            [IO.File]::WriteAllText("$nDir\home\sessions\child.jsonl",($ncLines -join "`n")+"`n",$utf8NoBom)
        } elseif ($nc -eq 'dup-response') {
            # Put cr-dup on parent AND child!
            $npDupLines=@(
                (New-AnonMeta $day1.AddMinutes(-10) 'th-np' 'th-np' $identity),
                (@{timestamp=$day1.AddMinutes(-5).ToString('o');type='event_msg';payload=@{type='task_started';root_turn_id='pt-d';turn_id='pt-d'}} | ConvertTo-Json -Depth 6 -Compress),
                (New-AnonRec $day1 'th-np' 'th-np' 'pt-d' 'cr-dup' (New-AnonTok 12000 3000 500)),
                (New-AnonCount $day1.AddMilliseconds(20) (New-AnonTok 100000 40000 2000) (New-AnonTok 100000 40000 2000) $false),
                (New-AnonCount $day3Anchor (New-AnonTok 200000 120000 4000) (New-AnonTok 100000 80000 2000) $true)
            )
            $npDupPrefix=($npDupLines -join "`n") + "`n"
            [IO.File]::WriteAllText("$nDir\home\sessions\parent.jsonl",$npDupPrefix,$utf8NoBom)
            $ncLines=@(
                (New-AnonMeta $day3Fork 'th-nc' 'th-nc' $identity 'openai' 'th-np' @{thread_id='th-np';end_ordinal_exclusive=$npDupLines.Count;end_byte_offset=[Text.Encoding]::UTF8.GetByteCount($npDupPrefix)}),
                (@{timestamp=$day3Child.AddSeconds(-30).ToString('o');type='event_msg';payload=@{type='task_started';root_turn_id='ct-d';turn_id='ct-d'}} | ConvertTo-Json -Depth 6 -Compress),
                (New-AnonRec $day3Child.AddMilliseconds(-10) 'th-nc' 'th-nc' 'ct-d' 'cr-dup' (New-AnonTok 12000 3000 500)),
                (New-AnonCount $day3Child (New-AnonTok 212000 123000 4500) (New-AnonTok 12000 3000 500) $true)
            )
            [IO.File]::WriteAllText("$nDir\home\sessions\child.jsonl",($ncLines -join "`n")+"`n",$utf8NoBom)
        } else {
            $nBase=@{thread_id='th-np'}
            if ($nc -eq 'parent-session') { $nBase.session_id='other-stream' }
            if ($nc -ne 'no-position') {
                $nBase.end_ordinal_exclusive=$useOrd
                $nBase.end_byte_offset=$useBytes
            }
            $ncLines=@((New-AnonMeta $day3Fork 'th-nc' 'th-nc' $identity 'openai' 'th-np' $nBase))
            if ($nc -eq 'prefix-corrupt') {
                # Missing task_started before token_usage_record triggers PrefixCorrupt=true
                $ncLines += (New-AnonRec $day3Child.AddMilliseconds(-10) 'th-nc' 'th-nc' 'ct-bad' 'cr-bad' $cLst)
            }
            $ncLines += (New-AnonCount $day3Child $cTot $cLst $true)
            [IO.File]::WriteAllText("$nDir\home\sessions\child.jsonl",($ncLines -join "`n")+"`n",$utf8NoBom)
        }
        $nRecv=(Wrap-ForkV3 (Run-CaseUpload $nDir $scanAt).snapshot $scanAt).Peer
        if (!$nRecv.ContainsKey('gapInfo') -or !$nRecv.gapInfo.ContainsKey('openUntil') -or
            [long]$nRecv.gapInfo.openUntil -ne $childSlot -or $nRecv.ContainsKey('gapEvidence')) {
            throw "F2 negative case '$nc' failed to stay hard openUntil=$childSlot without gapEvidence (open=$($nRecv.gapInfo.openUntil) hasEv=$($nRecv.ContainsKey('gapEvidence')))"
        }
    }

    # F3: Multi-fork (2 children forked at different parent anchors) + Missing parent returning later.
    $f3=Seed-CaseDir 'f3-multi'
    $m1Lines=@(
        (New-AnonMeta $day1.AddMinutes(-10) 'th-mp' 'th-mp' $identity),
        (New-AnonCount $day1 (New-AnonTok 100000 40000 2000) (New-AnonTok 100000 40000 2000) $false),
        (New-AnonCount $day3Anchor (New-AnonTok 200000 120000 4000) (New-AnonTok 100000 80000 2000) $true)
    )
    $m1Text=($m1Lines -join "`n") + "`n"
    $m1Bytes=[Text.Encoding]::UTF8.GetByteCount($m1Text)
    $m2Line=New-AnonCount $day3Post1 (New-AnonTok 250000 140000 5000) (New-AnonTok 50000 20000 1000) $true
    $m2Text=$m1Text + $m2Line + "`n"
    $m2Bytes=[Text.Encoding]::UTF8.GetByteCount($m2Text)
    $m3Line=New-AnonCount $day3Post2 (New-AnonTok 260000 145000 5200) (New-AnonTok 10000 5000 200) $true
    # First write ONLY child1 (parent missing!) -> should emit gapEvidence (initialSlots=[childSlot]).
    $mc1Lines=@(
        (New-AnonMeta $day3Fork 'th-mc1' 'th-mc1' $identity 'openai' 'th-mp' @{thread_id='th-mp';end_ordinal_exclusive=$m1Lines.Count;end_byte_offset=$m1Bytes}),
        (New-AnonCount $day3Child (New-AnonTok 212000 123000 4500) (New-AnonTok 12000 3000 500) $true)
    )
    [IO.File]::WriteAllText("$f3\home\sessions\child1.jsonl",($mc1Lines -join "`n")+"`n",$utf8NoBom)
    $f3Before=(Wrap-ForkV3 (Run-CaseUpload $f3 $scanAt).snapshot $scanAt).Peer
    if (!$f3Before.ContainsKey('gapEvidence') -or [long]$f3Before.gapEvidence.initialSlots[0] -ne $childSlot -or (Sum-BucketTokens $f3Before) -ne 12500) {
        throw "F3 child alone (missing parent) should emit initialSlots=[$childSlot] and 12500 tokens"
    }
    # Now parent + child2 arrive!
    [IO.File]::WriteAllText("$f3\home\sessions\parent.jsonl",$m2Text+$m3Line+"`n",$utf8NoBom)
    $mc2Lines=@(
        (New-AnonMeta $day3Post1.AddMinutes(5) 'th-mc2' 'th-mc2' $identity 'openai' 'th-mp' @{thread_id='th-mp';end_ordinal_exclusive=($m1Lines.Count+1);end_byte_offset=$m2Bytes}),
        (New-AnonCount $day3Post1.AddMinutes(10) (New-AnonTok 258000 142000 5400) (New-AnonTok 8000 2000 400) $true)
    )
    [IO.File]::WriteAllText("$f3\home\sessions\child2.jsonl",($mc2Lines -join "`n")+"`n",$utf8NoBom)
    $f3After=(Wrap-ForkV3 (Run-CaseUpload $f3 $scanAt).snapshot $scanAt).Peer
    # Parent official: 102000 + 51000 + 10200 = 163200; child1: 12500; child2: 8400 -> total 184100; only Day 1 slot protected!
    if ($f3After.partialDays.Count -ne 1 -or $f3After.gapInfo.ContainsKey('openUntil') -or $f3After.ContainsKey('gapEvidence') -or
        [long]$f3After.gapInfo.slots[0] -ne $day1Slot -or (Sum-BucketTokens $f3After) -ne 184100) {
        throw "F3 parent return + multi-fork mismatch: partial=$($f3After.partialDays.Count) open=$($f3After.gapInfo.ContainsKey('openUntil')) tok=$(Sum-BucketTokens $f3After)"
    }

    # The grandchild inherits child1's counter and contributes only 3,100 tokens.
    $grandBase=@{thread_id='th-mc1';end_ordinal_exclusive=$mc1Lines.Count;end_byte_offset=(Get-Item -LiteralPath "$f3\home\sessions\child1.jsonl").Length}
    $grandLines=@(
        (New-AnonMeta $day3Post1 'th-gc' 'th-gc' $identity 'openai' 'th-mc1' $grandBase),
        (New-AnonCount $day3Post2.AddMinutes(5) (New-AnonTok 215000 124000 4600) (New-AnonTok 3000 1000 100) $true)
    )
    [IO.File]::WriteAllText("$f3\home\sessions\grand.jsonl",($grandLines -join "`n")+"`n",$utf8NoBom)
    $nested=(Wrap-ForkV3 (Run-CaseUpload $f3 $scanAt).snapshot $scanAt).Peer
    if ($nested.gapInfo.ContainsKey('openUntil') -or $nested.ContainsKey('gapEvidence') -or $nested.gapInfo.slots.Count -ne 1 -or
        [long]$nested.gapInfo.slots[0] -ne $day1Slot -or (Sum-BucketTokens $nested) -ne 187200) {
        throw 'F3 nested fork changed the ancestor gap or counted an inherited balance twice'
    }

    # F4: Rule 17 upgrade, re-sync and rolling calibration recovery.
    $f4Dir=Seed-CaseDir 'f4-upgrade'
    Copy-Item -LiteralPath "$f1a\home\sessions\parent.jsonl" -Destination "$f4Dir\home\sessions\parent.jsonl"
    Copy-Item -LiteralPath "$f1a\home\sessions\child.jsonl" -Destination "$f4Dir\home\sessions\child.jsonl"
    $f4Run1=Run-CaseUpload $f4Dir $scanAt
    $f4Db=(Get-ChildItem -LiteralPath $f4Dir -Filter 'machine-usage.*.v1.sqlite' | Select-Object -First 1).FullName
    if (!$f4Db) { throw 'F4 missing SQLite ledger' }
    # Simulate a Rule 17 database state where E01 had not been resolved (meta.rules=17 + open BASELINE_MISSING gap at childSlot).
    $f4PeerR17=$codec.DeserializeObject($codec.Serialize($f4Run1.snapshot))
    $f4PeerR17['gapInfo']=@{v=1;openUntil=$childSlot;slots=@($day1Slot)}
    $f4PeerR17['partialDays']=[string[]](0..90 | ForEach-Object { $scanAt.AddDays($_-90).UtcDateTime.ToString('yyyy-MM-dd') })
    $r17Wrap=Wrap-ForkV3 $f4PeerR17 $scanAt
    # Downgrade meta.rules to 17 on disk via LedgerSqlite helper from loaded assembly.
    $ledgerDbType=$parent.GetNestedType('LocalUsage','NonPublic').GetNestedType('LedgerDb','NonPublic')
    $dbInst=[Activator]::CreateInstance($ledgerDbType,@($f4Db,$false))
    try { $dbInst.Exec('UPDATE meta SET rules=17;') } finally { $dbInst.Dispose() }
    # The upgraded worker keeps usage and changes the binding to trigger re-sync.
    $f4Run2=Run-CaseUpload $f4Dir $scanAt
    $dbCheck=[Activator]::CreateInstance($ledgerDbType,@($f4Db,$true))
    try {
        $stmt=$dbCheck.Prepare('SELECT rules FROM meta')
        try {
            if (!$stmt.Step() -or $stmt.Int(0) -ne 24) { throw 'F4 ledger did not upgrade from rules 17 to 24' }
        } finally { $stmt.Dispose() }
    } finally { $dbCheck.Dispose() }
    $r18Wrap=Wrap-ForkV3 $f4Run2.snapshot $scanAt $r17Wrap.Wire.contentHash
    if ($null -eq $r18Wrap.Wire -or $r18Wrap.Wire.contentHash -eq $r17Wrap.Wire.contentHash -or
        $r18Wrap.Peer.scanBinding -eq $r17Wrap.Peer.scanBinding) {
        throw 'F4 gap change after 17->20 upgrade did not produce a new UploadBody / scanBinding for re-sync'
    }

    # Verify real packaged --usage-worker closed-period + live-cycle RollingCalibration recovery of legacy Proof==null samples after gap clears!
    $ownerRoot=Join-Path $tmp 'f4-owner'
    $null=New-Item -ItemType Directory -Path "$ownerRoot\logs\sessions","$ownerRoot\account-usage-history\$acctHash","$ownerRoot\sync-cache" -Force
    $ownerExe=(Copy-Item -LiteralPath $exe -Destination $ownerRoot -PassThru).FullName
    [IO.File]::WriteAllText("$ownerRoot\logs\auth.json",('{"tokens":{"account_id":"'+$identity+'","access_token":"anon-tok"}}'),$utf8NoBom)
    $calAsm=[Reflection.Assembly]::Load($assembly)
    $calParent=$calAsm.GetType('CodexNativeQuotaPatch')
    $calSync=$calParent.GetNestedType('UsageSync','NonPublic')
    [void]$calParent.GetNestedType('ReferencePlans','NonPublic').GetMethod('Write').Invoke($null,@([string]$ownerRoot,$acctKey,'pro200'))
    $ownerCfg=$codec.DeserializeObject('{"groupId":"grp-f","memberId":"owner","role":"admin","enabled":true,"shareSamples":true,"estimateMode":"rolling"}')
    [void]$calSync.GetMethod('SaveConfig',$flags).Invoke($null,@([string]$ownerRoot,$acctHash,$ownerCfg,$null))
    $ownerCachePath=$calSync.GetMethod('CachePath',$flags).Invoke($null,@([string]$ownerRoot,$acctHash))
    # Seed owner official history and local logs for closed period (days -11..-8) AND live period (days -4..-1).
    $ownerHist="$ownerRoot\account-usage-history\$acctHash"
    $closedUsed=0.0
    $ownClosedLines=@((New-AnonMeta $closedStart 'th-own-c' 'th-own-c' $identity))
    $cumC=0L
    for ($i=0; $i -lt 3; $i++) {
        $t=$closedStart.AddDays($i).AddHours(3)
        [IO.File]::AppendAllText("$ownerHist\$($t.UtcDateTime.ToString('yyyy-MM-dd')).jsonl",(@{at=$t.ToString('o');used=$closedUsed;reset=$closedReset;segment='own-c'} | ConvertTo-Json -Compress)+[char]10,$utf8NoBom)
        $cumC += 25000000L
        $ownClosedLines += (@{timestamp=$t.AddMinutes(1).ToString('o');type='turn_context';payload=@{model=$model;service_tier='default';root_turn_id="oc-$i";turn_id="oc-$i"}} | ConvertTo-Json -Depth 6 -Compress)
        $ownClosedLines += (New-AnonCount $t.AddMinutes(2) (New-AnonTok $cumC 0 0 0) (New-AnonTok 25000000 0 0 0) $true 'pro' $closedReset ([int]$closedUsed + 5))
        $closedUsed += 10.0
        [IO.File]::AppendAllText("$ownerHist\$($t.AddMinutes(5).UtcDateTime.ToString('yyyy-MM-dd')).jsonl",(@{at=$t.AddMinutes(5).ToString('o');used=$closedUsed;reset=$closedReset;segment='own-c'} | ConvertTo-Json -Compress)+[char]10,$utf8NoBom)
    }
    [IO.File]::WriteAllText("$ownerRoot\logs\sessions\own-closed.jsonl",($ownClosedLines -join "`n")+"`n",$utf8NoBom)
    $liveUsed=0.0
    $ownLiveLines=@((New-AnonMeta $cycleStart 'th-own-l' 'th-own-l' $identity))
    $cumL=0L
    for ($i=0; $i -lt 3; $i++) {
        $t=$cycleStart.AddDays($i).AddHours(4)
        [IO.File]::AppendAllText("$ownerHist\$($t.UtcDateTime.ToString('yyyy-MM-dd')).jsonl",(@{at=$t.ToString('o');used=$liveUsed;reset=$cycleReset;segment='own-l'} | ConvertTo-Json -Compress)+[char]10,$utf8NoBom)
        $cumL += 25000000L
        $ownLiveLines += (@{timestamp=$t.AddMinutes(1).ToString('o');type='turn_context';payload=@{model=$model;service_tier='default';root_turn_id="ol-$i";turn_id="ol-$i"}} | ConvertTo-Json -Depth 6 -Compress)
        $ownLiveLines += (New-AnonCount $t.AddMinutes(2) (New-AnonTok $cumL 0 0 0) (New-AnonTok 25000000 0 0 0) $true 'pro' $cycleReset ([int]$liveUsed + 5))
        $liveUsed += 10.0
        [IO.File]::AppendAllText("$ownerHist\$($t.AddMinutes(5).UtcDateTime.ToString('yyyy-MM-dd')).jsonl",(@{at=$t.AddMinutes(5).ToString('o');used=$liveUsed;reset=$cycleReset;segment='own-l'} | ConvertTo-Json -Compress)+[char]10,$utf8NoBom)
    }
    $runWhen=$cycleStart.AddDays(4)
    [IO.File]::AppendAllText("$ownerHist\$($runWhen.UtcDateTime.ToString('yyyy-MM-dd')).jsonl",(@{at=$runWhen.ToString('o');used=$liveUsed;reset=$cycleReset;segment='own-l'} | ConvertTo-Json -Compress)+[char]10,$utf8NoBom)
    [IO.File]::AppendAllText("$ownerHist\$($runWhen.AddMinutes(5).UtcDateTime.ToString('yyyy-MM-dd')).jsonl",(@{at=$runWhen.AddMinutes(5).ToString('o');used=$liveUsed;reset=$cycleReset;segment='own-l'} | ConvertTo-Json -Compress)+[char]10,$utf8NoBom)
    [IO.File]::WriteAllText("$ownerRoot\logs\sessions\own-live.jsonl",($ownLiveLines -join "`n")+"`n",$utf8NoBom)

    $f4Source=$codec.DeserializeObject(('{"planName":"pro","selectedPlan":"pro200","apiModels":{"'+$model+'":1800},"models":{"'+$model+'":5000000},"status":"ok","referenceKind":"current"}'))
    $f4BookPath="$ownerRoot\account-calibration\$acctHash\pro200\rolling-v1.json"

    function Invoke-F4OwnerWorker($peerSnap,[DateTimeOffset]$when,[string]$etag) {
        $cache=$codec.DeserializeObject(('{"groupId":"grp-f","memberId":"owner","etag":"'+$etag+'","lastSyncAt":"'+$when.ToString('o')+'"}'))
        $pArr=[object[]]::new(1); $pArr[0]=$peerSnap
        $cache['peers']=$pArr
        [void]$calSync.GetMethod('SaveCache',$flags).Invoke($null,@($ownerCachePath,$cache))
        $psi=[Diagnostics.ProcessStartInfo]::new($ownerExe,'--usage-worker')
        $psi.UseShellExecute=$false; $psi.CreateNoWindow=$true
        $psi.RedirectStandardInput=$true; $psi.RedirectStandardOutput=$true
        $psi.EnvironmentVariables['CODEX_HOME']="$ownerRoot\logs"
        $p=[Diagnostics.Process]::Start($psi)
        try {
            $req=@{kind='calibrate';key=$acctKey;source=$f4Source;at=$when.UtcTicks;ledger=$true;cache=$cache}
            $p.StandardInput.WriteLine(($req | ConvertTo-Json -Depth 12 -Compress))
            $p.StandardInput.WriteLine('-'); $p.StandardInput.WriteLine('-'); $p.StandardInput.Close()
            $rd=$p.StandardOutput.ReadToEndAsync()
            if (!$p.WaitForExit(15000)) { $p.Kill(); throw 'F4 owner worker timeout' }
            $lines=$rd.Result -split '\r?\n'
            if ($p.ExitCode -ne 0) { throw "F4 owner worker exited $($p.ExitCode)" }
            $reply=$codec.DeserializeObject($lines[0])
            if (!$reply.complete -or !$reply.ContainsKey('reference')) { throw "F4 owner worker calibration incomplete: $($lines[0])" }
        } finally { $p.Dispose() }
        $calSync.GetMethod('InvalidateActivePreview',$flags).Invoke($null,$null)
        [void]$calSync.GetMethod('PreloadActivePreview').Invoke($null,@([string]$ownerRoot,$acctKey,'pro200',$when,$null,[Nullable[double]]$cycleReset))
        $loadedCache=$calSync.GetMethod('Cache',$flags).Invoke($null,@($ownerCachePath,$ownerCfg))
        $st=$calSync.GetMethod('Status',$flags).Invoke($null,@([string]$ownerRoot,'status',$ownerCfg,$loadedCache,"$ownerRoot\logs",$acctKey))
        $bk=$codec.DeserializeObject([IO.File]::ReadAllText($f4BookPath))
        return @{ Status=$st; Book=$bk; Path=$f4BookPath }
    }
    # Step 1: Establish clean baseline across closed period + live cycle (produces Days + Forecasts + Holdouts).
    $cleanPeerSnap=$codec.DeserializeObject($codec.Serialize($r18Wrap.Peer))
    $cleanPeerSnap['partialDays']=[string[]]@()
    $cleanPeerSnap['buckets']=[object[]]@()
    $cleanPeerSnap['phases']=''
    $cleanPeerSnap['accountSamples']=[object[]]@()
    [void]$cleanPeerSnap.Remove('gapInfo'); [void]$cleanPeerSnap.Remove('gapSlots'); [void]$cleanPeerSnap.Remove('gapEvidence')
    $cleanPeerSnap['scanBinding']='clean-init-1'
    $cleanPeerSnap['updatedAt']=$cycleStart.AddDays(2).ToUnixTimeSeconds()
    $cleanPeerSnap['relayUpdatedAt']=$cycleStart.AddDays(2).ToString('o')
    $null=Invoke-F4OwnerWorker $cleanPeerSnap $cycleStart.AddDays(2) 'et-1'
    $cleanPeerSnap['updatedAt']=$runWhen.ToUnixTimeSeconds()
    $cleanPeerSnap['relayUpdatedAt']=$runWhen.ToString('o')
    $cleanPeerSnap['scanBinding']='clean-init-2'
    $baseF4=Invoke-F4OwnerWorker $cleanPeerSnap $runWhen 'et-2'
    if ($baseF4.Book.Days.Count -lt 6 -or $baseF4.Book.Holdouts.Count -lt 1 -or $baseF4.Status.estimateAccuracy.status -ne 'current') {
        throw "F4 baseline expected >=6 Days (3 closed + 3 live), >=1 Holdout, current accuracy; got Days=$($baseF4.Book.Days.Count) Holdouts=$($baseF4.Book.Holdouts.Count) Acc=$($baseF4.Status.estimateAccuracy.status)"
    }
    $savedForecastCount=$baseF4.Book.Forecasts.Count
    $savedForecastRates=($baseF4.Book.Forecasts | ForEach-Object { "$($_.Day):$($_.Weekly)" }) -join ','
    # Step 2: Strip Proof to null (simulating pre-v3.7.6 book) and apply Rule 17 peer open hard gap -> suspends ALL Days & Holdouts!
    $stripped=$codec.DeserializeObject([IO.File]::ReadAllText($f4BookPath))
    foreach ($d in @($stripped.Days) + @($stripped.Holdouts)) { $d['Proof']=$null }
    [IO.File]::WriteAllText($f4BookPath,$codec.Serialize($stripped),$utf8NoBom)
    $r17PeerObj=$codec.DeserializeObject($codec.Serialize($r17Wrap.Peer))
    $r17PeerObj['buckets']=[object[]]@()
    $r17PeerObj['phases']=''
    $r17PeerObj['accountSamples']=[object[]]@()
    $r17PeerObj['updatedAt']=$runWhen.AddMinutes(1).ToUnixTimeSeconds()
    $r17PeerObj['relayUpdatedAt']=$runWhen.AddMinutes(1).ToString('o')
    $suspF4=Invoke-F4OwnerWorker $r17PeerObj $runWhen.AddMinutes(1) 'et-r17'
    if ($suspF4.Book.Days.Count -ne 0 -or $suspF4.Book.SuspendedDays.Count -lt 6 -or $suspF4.Book.Holdouts.Count -ne 0) {
        throw "F4 Rule 17 open gap must suspend all legacy Proof==null closed+live Days and Holdouts (Days=$($suspF4.Book.Days.Count) Susp=$($suspF4.Book.SuspendedDays.Count))"
    }
    # Step 3: Apply Rule 18 peer snapshot (only Day 1 02:02 UTC 5-min slot protected — closed period & live Days 0,1(04:00),2 are ALL clean!).
    $r18PeerObj=$codec.DeserializeObject($codec.Serialize($r18Wrap.Peer))
    $r18PeerObj['buckets']=[object[]]@()
    $r18PeerObj['phases']=''
    $r18PeerObj['accountSamples']=[object[]]@()
    $r18PeerObj['updatedAt']=$runWhen.AddMinutes(2).ToUnixTimeSeconds()
    $r18PeerObj['relayUpdatedAt']=$runWhen.AddMinutes(2).ToString('o')
    $recF4=Invoke-F4OwnerWorker $r18PeerObj $runWhen.AddMinutes(2) 'et-r18'
    foreach ($sample in @($recF4.Book.Days) + @($recF4.Book.Holdouts)) {
        if (!$sample.Proof.OfficialHash -or $sample.Proof.MemberHashes.Count -ne 2) {
            throw "F4 missing rebuilt official + two-member proof on recovered sample $($sample.Day)"
        }
    }
    $afterForecastRates=($recF4.Book.Forecasts | ForEach-Object { "$($_.Day):$($_.Weekly)" }) -join ','
    if ($recF4.Book.Days.Count -ne $baseF4.Book.Days.Count -or $recF4.Book.Holdouts.Count -ne $baseF4.Book.Holdouts.Count -or
        $recF4.Book.SuspendedDays.Count -ne 0 -or $recF4.Status.estimateAccuracy.status -ne 'current' -or
        $recF4.Book.Forecasts.Count -ne $savedForecastCount -or $afterForecastRates -ne $savedForecastRates) {
        throw "F4 Rule 18 recovery mismatch: Days=$($recF4.Book.Days.Count)/$($baseF4.Book.Days.Count) Holdouts=$($recF4.Book.Holdouts.Count)/$($baseF4.Book.Holdouts.Count) Acc=$($recF4.Status.estimateAccuracy.status) Forecasts=$afterForecastRates"
    }
    # Step 4: Pre-membership frozen Proof==null samples must check plan ownership on clean recovery and never fabricate Proof.
    $acctDir=Join-Path $ownerRoot "account-calibration\$acctHash"
    [IO.File]::WriteAllText((Join-Path $acctDir 'membership.json'),(@{changedAt=$cycleStart.UtcTicks}|ConvertTo-Json -Compress),$utf8NoBom)
    $frozenBook=$codec.DeserializeObject([IO.File]::ReadAllText($f4BookPath))
    $liveDays=New-Object System.Collections.ArrayList
    $preDays=New-Object System.Collections.ArrayList
    foreach ($d in @($frozenBook.Days)) {
        if ([long]$d['Last'] -lt $cycleStart.UtcTicks) {
            $d['Proof']=$null
            [void]$preDays.Add($d)
        } else { [void]$liveDays.Add($d) }
    }
    if ($preDays.Count -lt 3) { throw "F4 Step 4 expected >=3 pre-membership closed-period days; got $($preDays.Count)" }
    $frozenBook['Days']=[object[]]$liveDays.ToArray()
    $frozenBook['SuspendedDays']=[object[]]$preDays.ToArray()
    [IO.File]::WriteAllText($f4BookPath,$codec.Serialize($frozenBook),$utf8NoBom)
    # 4a: Negative control — closed period belonged to pro100, current plan is pro200 -> must NOT reinstate pre-membership samples.
    $planHistPath=Join-Path $acctDir 'plan-changes.json'
    [IO.File]::WriteAllText($planHistPath,('[{"Plan":"pro100","At":0},{"Plan":"pro200","At":'+$cycleStart.UtcTicks+'}]'),$utf8NoBom)
    $r18PeerObj['updatedAt']=$runWhen.AddMinutes(3).ToUnixTimeSeconds()
    $r18PeerObj['relayUpdatedAt']=$runWhen.AddMinutes(3).ToString('o')
    $planMismatchF4=Invoke-F4OwnerWorker $r18PeerObj $runWhen.AddMinutes(3) 'et-r18-plan-mismatch'
    if ($planMismatchF4.Book.Days.Count -ne $liveDays.Count -or $planMismatchF4.Book.SuspendedDays.Count -ne $preDays.Count) {
        throw "F4 Step 4a different-plan pre-membership Proof==null samples must not reinstate (Days=$($planMismatchF4.Book.Days.Count) Susp=$($planMismatchF4.Book.SuspendedDays.Count))"
    }
    # 4b: Positive control — closed period belonged to pro200 -> reinstates cleanly with Proof still null and forecasts untouched.
    [IO.File]::WriteAllText($planHistPath,'[{"Plan":"pro200","At":0}]',$utf8NoBom)
    $r18PeerObj['updatedAt']=$runWhen.AddMinutes(4).ToUnixTimeSeconds()
    $r18PeerObj['relayUpdatedAt']=$runWhen.AddMinutes(4).ToString('o')
    $planMatchF4=Invoke-F4OwnerWorker $r18PeerObj $runWhen.AddMinutes(4) 'et-r18-plan-match'
    $reinstatedPre=@($planMatchF4.Book.Days | Where-Object { [long]$_.Last -lt $cycleStart.UtcTicks })
    $reinstatedForecasts=($planMatchF4.Book.Forecasts | ForEach-Object { "$($_.Day):$($_.Weekly)" }) -join ','
    if ($planMatchF4.Book.Days.Count -ne $baseF4.Book.Days.Count -or $planMatchF4.Book.SuspendedDays.Count -ne 0 -or
        $reinstatedPre.Count -ne $preDays.Count -or (@($reinstatedPre | Where-Object { $_.Proof -ne $null }).Count -ne 0) -or
        $reinstatedForecasts -ne $savedForecastRates) {
        throw "F4 Step 4b same-plan pre-membership recovery failed or fabricated Proof (Days=$($planMatchF4.Book.Days.Count) Pre=$($reinstatedPre.Count) Susp=$($planMatchF4.Book.SuspendedDays.Count))"
    }
    Write-Host 'Worker fork inheritance boundary, ancestor risk isolation, negative controls, multi-fork, upgrade from rule 17 and closed-period recovery passed'
}
function Test-WorkerPaginatedSegmentReconciliation([string]$tmp) {
    # Real packaged --usage-worker, v3 sync, ledger upgrades and evidence revocation.
    $null=New-Item -ItemType Directory -Path $tmp -Force
    $utf8NoBom=[Text.UTF8Encoding]::new($false)
    $identity='r19-worker-acct-a'
    $identityB='r19-worker-acct-b'
    $acctKey=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@($identity))
    $acctHash=$acctKey.Replace('+','-').Replace('/','_').TrimEnd('=')
    $acctKeyB=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@($identityB))
    $acctHashB=$acctKeyB.Replace('+','-').Replace('/','_').TrimEnd('=')
    $wireKey=[byte[]](31..62)
    $tz=[TimeSpan]::FromHours(8)
    $reset=1798327834L
    $resetB=1798331434L
    $missingFn=$sync.GetMethod('MissingUsage',$flags)
    $localUsageType=$parent.GetNestedType('LocalUsage','NonPublic')
    $ledgerDbType=$localUsageType.GetNestedType('LedgerDb','NonPublic')
    $ledgerEntryFn=$localUsageType.GetMethod('LedgerEntry',$flags)

    function New-R19Bjt([int]$h,[int]$m,[int]$s,[int]$ms=0) { return [DateTimeOffset]::new(2026,12,22,$h,$m,$s,$ms,$tz) }
    function New-R19Tok([long]$inTok,[long]$cacTok,[long]$outTok,[long]$cw=-1) {
        $m=@{input_tokens=$inTok;cached_input_tokens=$cacTok;output_tokens=$outTok;total_tokens=($inTok+$outTok);reasoning_output_tokens=0}
        if ($cw -ge 0) { $m['cache_write_input_tokens']=$cw }
        return $m
    }
    function New-R19Cnt([DateTimeOffset]$at,$tot,$lst,[int]$used,[long]$resAt=0,[string]$plan='pro') {
        if ($resAt -le 0) { $resAt=$reset }
        $info=@{total_token_usage=$tot}
        if ($null -ne $lst) { $info['last_token_usage']=$lst }
        $payload=@{type='token_count';info=$info}
        if ($plan) { $payload['rate_limits']=@{limit_id='codex';plan_type=$plan;primary=@{used_percent=$used;window_minutes=10080;resets_at=$resAt}} }
        return (@{timestamp=$at.ToString('o');type='event_msg';payload=$payload} | ConvertTo-Json -Depth 8 -Compress)
    }
    function Seed-R19Case([string]$name) {
        $cDir=Join-Path $tmp $name
        $null=New-Item -ItemType Directory -Path "$cDir\home\sessions","$cDir\account-usage-history\$acctHash" -Force
        [void](Copy-Item -LiteralPath $exe -Destination $cDir -PassThru)
        [IO.File]::WriteAllText("$cDir\home\auth.json",('{"tokens":{"account_id":"'+$identity+'","access_token":"r19-tok"}}'),$utf8NoBom)
        $histFile="$cDir\account-usage-history\$acctHash\2026-12-22.jsonl"
        $rows=@(
            @((New-R19Bjt 10 31 8),28,'segA'),
            @((New-R19Bjt 10 33 44),28,'segA'),
            @((New-R19Bjt 10 38 27),28,'segB'),
            @((New-R19Bjt 11 55 53),31,'segB'),
            @((New-R19Bjt 13 15 56),32,'segB'),
            @((New-R19Bjt 13 20 3),32,'segC'),
            @((New-R19Bjt 13 29 20),33,'segC')
        )
        foreach ($r in $rows) {
            [IO.File]::AppendAllText($histFile,((@{at=$r[0].ToString('o');used=$r[1];reset=$reset;segment=$r[2]} | ConvertTo-Json -Compress)+[char]10),$utf8NoBom)
        }
        return $cDir
    }
    function Run-R19Upload([string]$tmp,[string]$key,[DateTimeOffset]$at) {
        $exe=Join-Path $tmp (Split-Path -Leaf $exe)
        Invoke-WorkerScan upload $true @{kind='upload';key=$key;at=$at.UtcTicks;ledger=$true}
    }
    function Wrap-R19V3($snap,[DateTimeOffset]$at,[string]$prevHash=$null) {
        $copy=$codec.DeserializeObject($codec.Serialize($snap))
        $copy['format']='codex-bar-sync'; $copy['v']=3; $copy['accountHash']=$acctHash
        $copy['memberId']='peer-r19'; $copy['nickname']='Peer R19'; $copy['bucketSeconds']=300; $copy['retentionDays']=90
        $wire=$sync.GetMethod('UploadBody',$flags).Invoke($null,@($copy,$at.ToUnixTimeSeconds(),$wireKey,'grp-r19','peer-r19',$prevHash,$false))
        if ($null -eq $wire) { return @{ Wire=$null; Peer=$null } }
        $peer=$sync.GetMethod('Decrypt',$flags).Invoke($null,@($wire.blob,$wireKey,'grp-r19','peer-r19',$acctHash))
        [void]$sync.GetMethod('AttachPaid',$flags).Invoke($null,@($peer,$wire.blob,$wire.paidBlob,$wireKey,'grp-r19','peer-r19'))
        $peer['relayUpdatedAt']=$at.ToUniversalTime().ToString('o')
        $peer['scanBinding']=[Convert]::ToBase64String([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($wire.blob+'|'+$wire.paidBlob))).Replace('+','-').Replace('/','_').TrimEnd('=')
        return @{ Wire=$wire; Peer=$peer }
    }
    function Sum-R19Tokens($snap) {
        if (!$snap.buckets -or $snap.buckets.Count -eq 0) { return 0L }
        return [long](($snap.buckets | ForEach-Object { [long]$_[2] + [long]$_[6] } | Measure-Object -Sum).Sum)
    }
    function Test-R19SampleBlocked($snap) {
        $g=$sync.GetMethod('CalibrationGaps',$flags).Invoke($null,@($codec.DeserializeObject('{}')))
        [void]$sync.GetMethod('AddPeerGaps',$flags).Invoke($null,@($snap,$g))
        return [bool]$missingFn.Invoke($null,@($g,(New-R19Bjt 10 38 27).UtcTicks,(New-R19Bjt 11 55 53).UtcTicks))
    }

    $scanAt=New-R19Bjt 13 35 0
    $p1At=New-R19Bjt 10 35 27 187
    $p2At=New-R19Bjt 13 17 29 721
    $p2NextAt=New-R19Bjt 13 25 0 0

    # P1: Exact minimal repro — Rule 19 reconciles cross-segment paginated BASELINE_MISSING, unblocks 10:38:27-11:55:53 locally & on v3 receiver, keeps total 750596 and HasBaseline=false!
    $c1=Seed-R19Case 'repro-pos'
    $p1Lines=@(
        (@{timestamp=(New-R19Bjt 10 30 0).ToString('o');type='session_meta';payload=@{id='th-r19';session_id='th-r19';creator_account_id=$identity;account_scoped=$true;model_provider='openai';timestamp=(New-R19Bjt 10 30 0).ToString('o')}} | ConvertTo-Json -Depth 8 -Compress),
        (New-R19Cnt $p1At (New-R19Tok 678622 634467 2291) (New-R19Tok 678622 634467 2291) 28)
    )
    $p1Text=($p1Lines -join "`n") + "`n"
    $p1Bytes=[Text.Encoding]::UTF8.GetByteCount($p1Text)
    [IO.File]::WriteAllText("$c1\home\sessions\p1.jsonl",$p1Text,$utf8NoBom)
    $p2Lines=@(
        (@{timestamp=(New-R19Bjt 13 17 0).ToString('o');type='session_meta';payload=@{
            id='th-r19';session_id='th-r19';creator_account_id=$identity;account_scoped=$true;model_provider='openai';
            history_mode='paginated';history_base=@{thread_id='th-r19';end_ordinal_exclusive=$p1Lines.Count;end_byte_offset=$p1Bytes};
            timestamp=(New-R19Bjt 10 30 0).ToString('o')
        }} | ConvertTo-Json -Depth 8 -Compress),
        (New-R19Cnt $p2At (New-R19Tok 738137 646883 2359) (New-R19Tok 59515 12416 68) 32),
        (New-R19Cnt $p2NextAt (New-R19Tok 748137 650883 2459) (New-R19Tok 10000 4000 100) 33)
    )
    [IO.File]::WriteAllText("$c1\home\sessions\p2.jsonl",($p2Lines -join "`n")+"`n",$utf8NoBom)

    $up1=Run-R19Upload $c1 $acctKey $scanAt
    $recv1=(Wrap-R19V3 $up1.snapshot $scanAt).Peer
    if ((Sum-R19Tokens $up1.snapshot) -ne 750596 -or (Sum-R19Tokens $recv1) -ne 750596 -or
        $up1.snapshot.partialDays.Count -ne 0 -or $recv1.partialDays.Count -ne 0 -or
        $up1.snapshot.ContainsKey('gapSlots') -or $recv1.ContainsKey('gapInfo') -or
        (Test-R19SampleBlocked $up1.snapshot) -or (Test-R19SampleBlocked $recv1)) {
        throw "R19 P1 repro failed: localTok=$(Sum-R19Tokens $up1.snapshot) recvTok=$(Sum-R19Tokens $recv1) partial=$($recv1.partialDays.Count)"
    }
    # Verify HasBaseline stays false on page-2 first reading in SQLite ledger (never mutated to true).
    $db1=(Get-ChildItem -LiteralPath $c1 -Filter 'machine-usage.*.v1.sqlite' | Select-Object -First 1).FullName
    $dbCheck=[Activator]::CreateInstance($ledgerDbType,@($db1,$true))
    try {
        $st=$dbCheck.Prepare('SELECT rules FROM meta')
        try { if (!$st.Step() -or $st.Int(0) -ne 24) { throw 'R19 P1 expected rules=24' } } finally { $st.Dispose() }
        $evKey='th-r19/'+$p2At.ToString('o')+'/738137/646883/2359'
        $evSt=$dbCheck.Prepare('SELECT payload FROM events WHERE k=?').Bind($evKey)
        try {
            if (!$evSt.Step()) { throw 'R19 P1 missing page-2 first event' }
            $ent=$ledgerEntryFn.Invoke($null,@(,[byte[]]$evSt.Blob(0)))
            if ($ent.HasBaseline) { throw 'R19 P1 must NOT set HasBaseline=true on reconciled event' }
        } finally { $evSt.Dispose() }
    } finally { $dbCheck.Dispose() }

    # P2: Worker restart + incremental tail append to p2 preserves 0 gaps and exact totals.
    $p2Extra=New-R19Cnt (New-R19Bjt 13 27 0) (New-R19Tok 753137 652883 2509) (New-R19Tok 5000 2000 50) 33
    [IO.File]::AppendAllText("$c1\home\sessions\p2.jsonl",$p2Extra+"`n",$utf8NoBom)
    $up2=Run-R19Upload $c1 $acctKey $scanAt
    $recv2=(Wrap-R19V3 $up2.snapshot $scanAt).Peer
    if ((Sum-R19Tokens $recv2) -ne 755646 -or $recv2.partialDays.Count -ne 0 -or (Test-R19SampleBlocked $recv2)) {
        throw "R19 P2 restart+append failed: tok=$(Sum-R19Tokens $recv2) partial=$($recv2.partialDays.Count)"
    }

    # P3: Incremental auth switch between pages (Account B at 11:30) restores 33-slot gap for BOTH A and B; removing it clears again!
    $histBDir=New-Item -ItemType Directory -Path "$c1\account-usage-history\$acctHashB" -Force
    $histBFile="$histBDir\2026-12-22.jsonl"
    [IO.File]::WriteAllText($histBFile,((@{at=(New-R19Bjt 11 30 0).ToString('o');used=10;reset=$resetB;segment='seg-b'} | ConvertTo-Json -Compress)+[char]10+
        (@{at=(New-R19Bjt 11 31 0).ToString('o');used=10;reset=$resetB;segment='seg-b'} | ConvertTo-Json -Compress)+[char]10),$utf8NoBom)
    $upSwA=Run-R19Upload $c1 $acctKey $scanAt
    [IO.File]::WriteAllText("$c1\home\auth.json",('{"tokens":{"account_id":"'+$identityB+'","access_token":"r19-tok-b"}}'),$utf8NoBom)
    $upSwB=Run-R19Upload $c1 $acctKeyB $scanAt
    [IO.File]::WriteAllText("$c1\home\auth.json",('{"tokens":{"account_id":"'+$identity+'","access_token":"r19-tok"}}'),$utf8NoBom)
    $recvSwA=(Wrap-R19V3 $upSwA.snapshot $scanAt).Peer
    if ($recvSwA.partialDays.Count -ne 1 -or $upSwA.snapshot.gapSlots.Count -ne 33 -or
        !(Test-R19SampleBlocked $recvSwA) -or $upSwB.snapshot.partialDays.Count -ne 1 -or
        $upSwB.snapshot.gapSlots.Count -ne 33 -or (Sum-R19Tokens $upSwB.snapshot) -ne 0) {
        throw "R19 P3 intervening Account B must restore 33-slot gap protecting both A and B"
    }
    Remove-Item -LiteralPath $histBFile -Force
    $upClear=Run-R19Upload $c1 $acctKey $scanAt
    if ($upClear.snapshot.partialDays.Count -ne 0 -or (Test-R19SampleBlocked $upClear.snapshot)) {
        throw 'R19 P3 removing Account B did not clear gap again'
    }

    # P4: Log correction on p1 revokes reconciliation; restoring exact p1 re-reconciles.
    $p1CorrLines=@($p1Lines[0],(New-R19Cnt $p1At (New-R19Tok 678620 634467 2291) (New-R19Tok 678620 634467 2291) 28))
    [IO.File]::WriteAllText("$c1\home\sessions\p1.jsonl",($p1CorrLines -join "`n")+"`n",$utf8NoBom)
    $upCorr=(Wrap-R19V3 (Run-R19Upload $c1 $acctKey $scanAt).snapshot $scanAt).Peer
    if ($upCorr.partialDays.Count -ne 1 -or !(Test-R19SampleBlocked $upCorr)) {
        throw 'R19 P4 p1 log correction must revoke reconciliation'
    }
    [IO.File]::WriteAllText("$c1\home\sessions\p1.jsonl",$p1Text,$utf8NoBom)
    $upRestRun=Run-R19Upload $c1 $acctKey $scanAt
    $upRest=(Wrap-R19V3 $upRestRun.snapshot $scanAt).Peer
    if ($upRest.partialDays.Count -ne 0 -or (Test-R19SampleBlocked $upRest) -or (Sum-R19Tokens $upRest) -ne 755646) {
        throw 'R19 P4 restoring exact p1 did not clear gap with preserved total'
    }

    # P5: Rule 18 upgrade and v3 re-sync with missing raw logs.
    $r18Snap=$codec.DeserializeObject($codec.Serialize($upRestRun.snapshot))
    $slotStart=[long]([Math]::Floor($p1At.ToUnixTimeSeconds()/300)*300)
    $slotEnd=[long]([Math]::Floor($p2At.ToUnixTimeSeconds()/300)*300)
    $r18Snap['partialDays']=[string[]]@('2026-12-22')
    $r18Snap['gapInfo']=@{v=1;ranges=@(,[long[]]@($slotStart,$slotEnd))}
    $r18Snap['gapSlots']=[long[]](0..32 | ForEach-Object { $slotStart + $_ * 300 })
    $r18Wrap=Wrap-R19V3 $r18Snap $scanAt
    if (!(Test-R19SampleBlocked $r18Wrap.Peer)) { throw 'R19 P5 simulated Rule 18 peer snapshot did not block sample' }
    $dbDowngrade=[Activator]::CreateInstance($ledgerDbType,@($db1,$false))
    try { $dbDowngrade.Exec('UPDATE meta SET rules=18;') } finally { $dbDowngrade.Dispose() }
    Remove-Item -LiteralPath "$c1\home\sessions\p1.jsonl","$c1\home\sessions\p2.jsonl" -Force
    $upUpg=Run-R19Upload $c1 $acctKey $scanAt
    $dbVerify=[Activator]::CreateInstance($ledgerDbType,@($db1,$true))
    try {
        $st=$dbVerify.Prepare('SELECT rules FROM meta')
        try { if (!$st.Step() -or $st.Int(0) -ne 24) { throw 'R19 P5 ledger did not upgrade from rules 18 to 24' } } finally { $st.Dispose() }
    } finally { $dbVerify.Dispose() }
    $r19Wrap=Wrap-R19V3 $upUpg.snapshot $scanAt $r18Wrap.Wire.contentHash
    if ($null -eq $r19Wrap.Wire -or $r19Wrap.Wire.contentHash -eq $r18Wrap.Wire.contentHash -or
        $r19Wrap.Peer.scanBinding -eq $r18Wrap.Peer.scanBinding -or
        $r19Wrap.Peer.partialDays.Count -ne 0 -or (Test-R19SampleBlocked $r19Wrap.Peer) -or
        (Sum-R19Tokens $r19Wrap.Peer) -ne 755646) {
        throw 'R19 P5 18->20 upgrade without raw logs did not clear gap, keep totals, or trigger v3 re-sync'
    }

    # P6: Real worker negative controls through v3 envelope (cached off-by-1, missing position, out-of-bounds, fork, subagent, cache_write mismatch).
    foreach ($neg in @('cached-off1','no-base','ord-oob','cw-mismatch','fork','subagent')) {
        $nDir=Seed-R19Case ("neg-$neg")
        $np1Lines=@(
            (@{timestamp=(New-R19Bjt 10 30 0).ToString('o');type='session_meta';payload=@{id="th-$neg";session_id="th-$neg";creator_account_id=$identity;account_scoped=$true;model_provider='openai'}} | ConvertTo-Json -Depth 8 -Compress),
            (New-R19Cnt $p1At (New-R19Tok 678622 634467 2291 $(if ($neg -eq 'cw-mismatch') { 5000 } else { -1 })) (New-R19Tok 678622 634467 2291 $(if ($neg -eq 'cw-mismatch') { 5000 } else { -1 })) 28)
        )
        $np1Text=($np1Lines -join "`n") + "`n"
        $np1Bytes=[Text.Encoding]::UTF8.GetByteCount($np1Text)
        [IO.File]::WriteAllText("$nDir\home\sessions\p1.jsonl",$np1Text,$utf8NoBom)
        $p2Id=if ($neg -in @('fork','subagent')) { "th-$neg-c" } else { "th-$neg" }
        $p2Meta=@{id=$p2Id;session_id=$p2Id;creator_account_id=$identity;account_scoped=$true;model_provider='openai';timestamp=(New-R19Bjt 13 17 0).ToString('o')}
        if ($neg -eq 'fork') { $p2Meta['forked_from_id']="th-$neg" }
        if ($neg -eq 'subagent') { $p2Meta['parent_thread_id']="th-$neg"; $p2Meta['source']=@{subagent='review'} }
        if ($neg -ne 'no-base') {
            $p2Meta['history_mode']='paginated'
            $p2Meta['history_base']=@{thread_id="th-$neg";end_ordinal_exclusive=$(if ($neg -eq 'ord-oob') { $np1Lines.Count + 1 } else { $np1Lines.Count });end_byte_offset=$np1Bytes}
        }
        $nTot=if ($neg -eq 'cached-off1') { New-R19Tok 738137 646884 2359 }
              elseif ($neg -eq 'cw-mismatch') { New-R19Tok 738137 646883 2359 6201 }
              else { New-R19Tok 738137 646883 2359 }
        $nLst=New-R19Tok 59515 12416 68 $(if ($neg -eq 'cw-mismatch') { 1200 } else { -1 })
        $np2Lines=@(
            (@{timestamp=(New-R19Bjt 13 17 0).ToString('o');type='session_meta';payload=$p2Meta} | ConvertTo-Json -Depth 8 -Compress),
            (New-R19Cnt $p2At $nTot $nLst 32)
        )
        [IO.File]::WriteAllText("$nDir\home\sessions\p2.jsonl",($np2Lines -join "`n")+"`n",$utf8NoBom)
        $nRecv=(Wrap-R19V3 (Run-R19Upload $nDir $acctKey $scanAt).snapshot $scanAt).Peer
        if ($nRecv.partialDays.Count -eq 0 -or !(Test-R19SampleBlocked $nRecv)) {
            throw "R19 P6 worker negative case '$neg' failed to retain gap protection"
        }
    }
    # P7: An unrelated session in the interval must be scored again using its original forecast.
    $cal=Seed-R19Case 'calibration'
    $hist="$cal\account-usage-history\$acctHash"
    $sessions="$cal\home\sessions"
    $null=New-Item -ItemType Directory -Path "$cal\account-reference-plans"
    [IO.File]::WriteAllText("$cal\account-reference-plans\$acctHash.txt",'pro200',$utf8NoBom)
    [IO.File]::WriteAllText("$sessions\p1.jsonl",$p1Text,$utf8NoBom)
    [IO.File]::WriteAllLines("$sessions\p2.jsonl",$p2Lines,$utf8NoBom)
    function Add-R19Sample([DateTimeOffset]$at,[int]$used,[string]$segment) {
        $line=@{at=$at.ToString('o');used=$used;reset=$reset;segment=$segment} | ConvertTo-Json -Compress
        [IO.File]::AppendAllText("$hist\$($at.ToString('yyyy-MM-dd')).jsonl",$line+[char]10,$utf8NoBom)
    }
    foreach ($row in @(@(-2,10,0,10,25000000),@(-1,10,10,18,20000000),@(0,11,28,31,7900000),@(0,17,33,37,10000000),@(1,10,37,44,17500000))) {
        $start=(New-R19Bjt $row[1] 0 0).AddDays($row[0])
        $id='work-'+$start.ToString('ddHH')
        if ($start.Hour -eq 11) {
            for ($m=-16;$m -le 54;$m+=6) { Add-R19Sample $start.AddMinutes($m) $(if ($m -le 2) {28} else {31}) 'segB' }
        } else {
            Add-R19Sample $start $row[2] $id
            Add-R19Sample $start.AddMinutes(5) $row[3] $id
        }
        $usage=New-R19Tok $row[4] 0 0 0
        [IO.File]::WriteAllLines("$sessions\$id.jsonl",@(
            (@{timestamp=$start.AddSeconds(5).ToString('o');type='session_meta';payload=@{id=$id;creator_account_id=$identity;model_provider='openai'}} | ConvertTo-Json -Compress),
            (@{timestamp=$start.AddSeconds(28).ToString('o');type='turn_context';payload=@{model='gpt-6.3-astra';service_tier='default';turn_id=$id;root_turn_id=$id}} | ConvertTo-Json -Compress),
            (New-R19Cnt $start.AddSeconds(131) $usage $usage ($row[2]+1))
        ),$utf8NoBom)
    }
    $at24=(New-R19Bjt 9 0 0).AddDays(2)
    Add-R19Sample $at24 44 'last'
    $dayFile="$hist\2026-12-22.jsonl"
    [IO.File]::WriteAllLines($dayFile,[string[]]([IO.File]::ReadAllLines($dayFile) | Sort-Object { ($_ | ConvertFrom-Json).at }),$utf8NoBom)
    function Read-R19Book([string]$tmp,[DateTimeOffset]$at) {
        $exe=Join-Path $tmp (Split-Path -Leaf $exe)
        $source=@{planName='pro';selectedPlan='pro200';apiModels=@{'gpt-6.3-astra'=1800};models=@{'gpt-6.3-astra'=5000000};status='ok';referenceKind='current'}
        $null=Invoke-WorkerScan calibrate $true @{kind='calibrate';key=$acctKey;source=$source;at=$at.UtcTicks;ledger=$true}
        $codec.DeserializeObject([IO.File]::ReadAllText("$tmp\account-calibration\$acctHash\pro200\rolling-v1.json"))
    }
    # Forecasts match samples by the worker's local date. 00:14 in Beijing
    # is the previous day on UTC runners. Pin before the first session on both.
    $forecastAt=New-R19Bjt 9 14 0
    $null=Read-R19Book $cal $forecastAt
    $null=Read-R19Book $cal $forecastAt.AddDays(1)
    $clean=Read-R19Book $cal $at24
    [IO.File]::WriteAllText("$sessions\p1.jsonl",($p1CorrLines -join "`n")+"`n",$utf8NoBom)
    $held=Read-R19Book $cal $at24.AddMinutes(3)
    [IO.File]::WriteAllText("$sessions\p1.jsonl",$p1Text,$utf8NoBom)
    $restored=Read-R19Book $cal $at24.AddMinutes(6)
    $first=(New-R19Bjt 10 38 27).UtcTicks
    if ($clean.Days.Count -ne 5 -or $clean.Holdouts.Count -ne 3 -or
        $held.Days.Count -ne 4 -or $held.Holdouts.Count -ne 2 -or
        $held.SuspendedDays.Count -ne 1 -or $held.SuspendedHoldouts.Count -ne 1 -or
        $held.SuspendedDays[0].First -ne $first -or $held.SuspendedHoldouts[0].First -ne $first -or
        $restored.SuspendedDays.Count -or $restored.SuspendedHoldouts.Count -or
        ($clean.Days.First -join ',') -ne ($restored.Days.First -join ',') -or
        ($clean.Holdouts.First -join ',') -ne ($restored.Holdouts.First -join ',') -or
        $clean.Forecasts.Count -eq 0 -or $codec.Serialize($clean.Forecasts) -cne $codec.Serialize($restored.Forecasts)) {
        throw 'Rule 19 must suspend and restore only the 10:38 sample without rewriting historical forecasts'
    }

    # Page 2 inherits only a prefix of page 1. Both subsequent responses on
    # page 1 are real, and the earlier response separated by settings must pair.
    $branch=Seed-R19Case 'partial-page'
    $p1Path="$branch\home\sessions\prior.jsonl"
    $p2Path="$branch\home\sessions\new.jsonl"
    function New-PageResponse([DateTimeOffset]$at,[string]$response,$total,$last,[int]$used) {
        $rootId="turn-$response"
        @{timestamp=$at.AddSeconds(-4).ToString('o');type='event_msg';payload=@{type='task_started';root_turn_id=$rootId;turn_id=$rootId}} | ConvertTo-Json -Compress
        @{timestamp=$at.AddSeconds(-3).ToString('o');type='token_usage_record';payload=@{thread_id='th-r20';root_turn_id=$rootId;response_id=$response;model='gpt-6.3-astra';service_tier='default';usage=$last}} | ConvertTo-Json -Depth 5 -Compress
        if ($response -eq 'older') {
            @{timestamp=$at.AddSeconds(-2).ToString('o');type='event_msg';payload=@{type='thread_settings_applied';thread_settings=@{model='gpt-6.3-astra';service_tier='default'}}} | ConvertTo-Json -Depth 5 -Compress
            @{timestamp=$at.AddSeconds(-1).ToString('o');type='response_item';payload=@{type='custom_tool_call_output'}} | ConvertTo-Json -Compress
        }
        New-R19Cnt $at $total $last $used
    }
    $older=New-R19Tok 164422 163792 2864 0
    $prefixLines=@(
        $p1Lines[0].Replace('th-r19','th-r20')
        New-PageResponse (New-R19Bjt 10 32 0) 'older' $older $older 28
        New-PageResponse $p1At 'anchor' (New-R19Tok 328803389 325217147 645108 0) (New-R19Tok 328638967 325053355 642244 0) 28
        '{"type":"response_item","payload":{}}'
    )
    $prefix=($prefixLines -join "`n")+"`n"
    $suffix=@(
        New-PageResponse (New-R19Bjt 10 36 0) 'tail-one' (New-R19Tok 328899349 325312325 645206 0) (New-R19Tok 95960 95178 98 0) 28
        New-PageResponse (New-R19Bjt 10 36 5) 'tail-two' (New-R19Tok 328995924 325408282 645324 0) (New-R19Tok 96575 95957 118 0) 28
    )
    $page1=$prefix+($suffix -join "`n")+"`n"
    [IO.File]::WriteAllText($p1Path,$page1,$utf8NoBom)
    $meta=$codec.DeserializeObject($p2Lines[0].Replace('th-r19','th-r20'))
    $meta.payload.timestamp=(New-R19Bjt 10 37 0).ToString('o')
    $meta.payload.history_base.end_ordinal_exclusive=$prefixLines.Count
    $meta.payload.history_base.end_byte_offset=$utf8NoBom.GetByteCount($prefix)
    $page2=@(
        $codec.Serialize($meta)
        New-PageResponse $p2At 'new' (New-R19Tok 328902225 325313019 645192 0) (New-R19Tok 98836 95872 84 0) 32
    )
    # Optionally run the real previous binary. In CI seed the same open
    # gap by hiding the declaration, then restore it with matching file stats.
    $oldPage2=$page2 -replace '"history_base"', '"history_stub"'
    $branchExe=Join-Path $branch (Split-Path $exe -Leaf)
    if ($Rule19Helper) {
        Copy-Item -LiteralPath $Rule19Helper -Destination $branchExe -Force
        [IO.File]::WriteAllLines($p2Path,[string[]]$page2,$utf8NoBom)
    } else {
        [IO.File]::WriteAllLines($p2Path,[string[]]$oldPage2,$utf8NoBom)
    }
    $written=[DateTime]::UtcNow.AddMinutes(-2)
    [IO.File]::SetLastWriteTimeUtc($p2Path,$written)
    $before=Wrap-R19V3 (Run-R19Upload $branch $acctKey $scanAt).snapshot $scanAt
    if ((Sum-R19Tokens $before.Peer) -ne 329740168 -or $before.Peer.partialDays.Count -ne 91 -or
        $before.Peer.gapInfo.openUntil -ne $slotEnd -or
        !(Test-R19SampleBlocked $before.Peer)) { throw 'Expected the original open gap without any lost usage' }
    $branchDb=(Get-ChildItem -LiteralPath $branch -Filter 'machine-usage.*.v1.sqlite').FullName
    if ($Rule19Helper) {
        Copy-Item -LiteralPath $exe -Destination $branchExe -Force
    } else {
        $db=[Activator]::CreateInstance($ledgerDbType,@($branchDb,$false))
        try { $db.Exec('UPDATE meta SET rules=19;') } finally { $db.Dispose() }
        [IO.File]::WriteAllLines($p2Path,[string[]]$page2,$utf8NoBom)
        [IO.File]::SetLastWriteTimeUtc($p2Path,$written)
    }
    # An absent raw page cannot certify a cut between snapshots in the old
    # frame. Its unchanged return must trigger a scan even after the upgrade.
    [IO.File]::Move($p1Path,"$branch\prior.jsonl")
    [IO.File]::Move($p2Path,"$branch\new.jsonl")
    $offline=(Run-R19Upload $branch $acctKey $scanAt).snapshot
    if ((Sum-R19Tokens $offline) -ne 329740168 -or !(Test-R19SampleBlocked $offline)) {
        throw 'Rule 20 lost committed usage or cleared protection without prefix evidence'
    }
    [IO.File]::Move("$branch\prior.jsonl",$p1Path)
    [IO.File]::Move("$branch\new.jsonl",$p2Path)
    foreach ($pass in 1,2) {
        $localPage=(Run-R19Upload $branch $acctKey $scanAt).snapshot
        $wrapped=Wrap-R19V3 $localPage $scanAt $before.Wire.contentHash
        if (!$wrapped.Wire -or $wrapped.Wire.contentHash -eq $before.Wire.contentHash) {
            throw 'Rule 20 did not trigger a v3 update after resolving the partial page'
        }
        foreach ($snap in $localPage,$wrapped.Peer) {
            if ((Sum-R19Tokens $snap) -ne 329740168 -or $snap.partialDays.Count -or $snap.ContainsKey('gapInfo') -or
                (Test-R19SampleBlocked $snap)) {
                throw "Rule 20 partial page pass $pass, tokens=$(Sum-R19Tokens $snap) partial=$($snap.partialDays.Count)"
            }
        }
    }
    $db=[Activator]::CreateInstance($ledgerDbType,@($branchDb,$true))
    try {
        $st=$db.Prepare('SELECT payload,owner,(SELECT rules FROM meta) FROM events ORDER BY at')
        try {
            foreach ($tokens in '164422/163792/2864','328638967/325053355/642244','95960/95178/98','96575/95957/118','98836/95872/84') {
                if (!$st.Step() -or $st.Text(1) -cne $acctKey -or $st.Int(2) -ne 24) { throw 'Rule 24 lost usage or owner' }
                $entry=$ledgerEntryFn.Invoke($null,@(,[byte[]]$st.Blob(0)))
                if (!$entry.Response -or $entry.Usage.Key -ne $tokens -or $entry.Model -ne 'gpt-6.3-astra' -or
                    $entry.ServiceTier -ne 0 -or ($entry.At -eq $p2At -and $entry.HasBaseline)) {
                    throw "Rule 20 changed the response, pricing or baseline at $($entry.At)"
                }
            }
            if ($st.Step()) { throw 'Rule 20 duplicated a response' }
        } finally { $st.Dispose() }
    } finally { $db.Dispose() }

    # A late declaration restores already suspended training and validation
    # rows. All partial-page usage is outside the original validation window.
    [IO.File]::WriteAllText("$sessions\prior.jsonl",$page1,$utf8NoBom)
    [IO.File]::WriteAllLines("$sessions\new.jsonl",[string[]]$oldPage2,$utf8NoBom)
    $blocked=Read-R19Book $cal $at24.AddMinutes(9)
    [IO.File]::WriteAllLines("$sessions\new.jsonl",[string[]]$page2,$utf8NoBom)
    $resumed=Read-R19Book $cal $at24.AddMinutes(12)
    if ($first -notin $blocked.SuspendedHoldouts.First -or $first -notin $blocked.SuspendedDays.First -or
        $resumed.SuspendedDays.Count -or $resumed.SuspendedHoldouts.Count -or
        ($restored.Days.First -join ',') -ne ($resumed.Days.First -join ',') -or
        ($restored.Holdouts.First -join ',') -ne ($resumed.Holdouts.First -join ',') -or
        $codec.Serialize($restored.Forecasts) -cne $codec.Serialize($resumed.Forecasts)) {
        throw 'Rule 20 did not restore the 10:38 sample under the original forecast'
    }
    Write-Host 'Worker paginated segment and prefix reconciliation, v3 sync, restart, revocation, upgrades from rules 18/19, negative controls and calibration recovery passed'
}
function Test-WorkerRule21MultiPageAndForkRegressions([string]$baseDir) {
    $utf8NoBom=[Text.UTF8Encoding]::new($false)
    $codec=[Web.Script.Serialization.JavaScriptSerializer]::new()
    $codec.MaxJsonLength=64*1024*1024
    $identity='r21-worker-acct'
    $identityB='r21-worker-acct-b'
    $wireKey=[byte[]](1..32 | ForEach-Object { [byte](($_ * 17) % 251) })
    $flags=[Reflection.BindingFlags]'NonPublic,Public,Static'
    $assembly=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exe))
    $parent=$assembly.GetType('CodexNativeQuotaPatch')
    $acctKey=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@($identity))
    $acctHash=$acctKey.Replace('+','-').Replace('/','_').TrimEnd('=')
    $acctKeyB=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@($identityB))
    $acctHashB=$acctKeyB.Replace('+','-').Replace('/','_').TrimEnd('=')
    $sync=$parent.GetNestedType('UsageSync','NonPublic')
    $localType=$parent.GetNestedType('LocalUsage','NonPublic')
    $ledgerDbType=$localType.GetNestedType('LedgerDb','NonPublic')
    $ledgerEntryFn=$localType.GetMethod('LedgerEntry',$flags)
    $missingFn=$sync.GetMethod('MissingUsage',$flags)
    $tz=[TimeSpan]::FromHours(8)
    function New-R21Bjt([int]$month,[int]$day,[int]$h,[int]$m,[int]$s,[int]$ms=0) {
        return [DateTimeOffset]::new(2026,$month,$day,$h,$m,$s,$ms,$tz)
    }
    function New-R21ZstRle([string]$prefix,[int]$padSpaces,[string]$suffix) {
        $a=$utf8NoBom.GetBytes($prefix)
        $b=$utf8NoBom.GetBytes($suffix)
        $total=$a.Length+$padSpaces+$b.Length
        $ms=[IO.MemoryStream]::new()
        try {
            $ms.Write([byte[]]@(0x28,0xb5,0x2f,0xfd,0xa0),0,5)
            $ms.Write([BitConverter]::GetBytes([int]$total),0,4)
            $hdrA=($a.Length -shl 3)
            $ms.Write([byte[]]@([byte]($hdrA -band 0xff),[byte](($hdrA -shr 8) -band 0xff),[byte](($hdrA -shr 16) -band 0xff)),0,3)
            $ms.Write($a,0,$a.Length)
            $rem=$padSpaces
            while ($rem -gt 0) {
                $chunk=[Math]::Min($rem,65535)
                $hdrR=($chunk -shl 3) -bor 2
                $ms.Write([byte[]]@([byte]($hdrR -band 0xff),[byte](($hdrR -shr 8) -band 0xff),[byte](($hdrR -shr 16) -band 0xff),0x20),0,4)
                $rem-=$chunk
            }
            $hdrB=($b.Length -shl 3) -bor 1
            $ms.Write([byte[]]@([byte]($hdrB -band 0xff),[byte](($hdrB -shr 8) -band 0xff),[byte](($hdrB -shr 16) -band 0xff)),0,3)
            $ms.Write($b,0,$b.Length)
            return $ms.ToArray()
        } finally { $ms.Dispose() }
    }
    function New-R21ZstRaw([string]$text) {
        $raw=$utf8NoBom.GetBytes($text)
        $ms=[IO.MemoryStream]::new()
        try {
            $ms.Write([byte[]]@(0x28,0xb5,0x2f,0xfd,0xa0),0,5)
            $ms.Write([BitConverter]::GetBytes([int]$raw.Length),0,4)
            $off=0
            while ($off -lt $raw.Length) {
                $chunk=[Math]::Min($raw.Length-$off,131072)
                $last=if ($off+$chunk -ge $raw.Length) { 1 } else { 0 }
                $hdr=($chunk -shl 3) -bor $last
                $ms.Write([byte[]]@([byte]($hdr -band 0xff),[byte](($hdr -shr 8) -band 0xff),[byte](($hdr -shr 16) -band 0xff)),0,3)
                $ms.Write($raw,$off,$chunk)
                $off+=$chunk
            }
            return $ms.ToArray()
        } finally { $ms.Dispose() }
    }
    function Seed-R21Case([string]$name,[object[]]$histRows) {
        $dir=Join-Path $baseDir $name
        $null=New-Item -ItemType Directory -Path "$dir\home\sessions","$dir\home\archived_sessions","$dir\account-usage-history\$acctHash" -Force
        Copy-Item -LiteralPath $exe -Destination (Join-Path $dir (Split-Path -Leaf $exe)) -Force
        [IO.File]::WriteAllText("$dir\home\auth.json",('{"tokens":{"account_id":"'+$identity+'","access_token":"r21-tok"}}'),$utf8NoBom)
        $byDay=@{}
        foreach ($row in $histRows) {
            $day=$row.at.UtcDateTime.ToString('yyyy-MM-dd')
            $targetHash=if ($row.acctHash) { $row.acctHash } else { $acctHash }
            $key=$targetHash+'|'+$day
            if (!$byDay.ContainsKey($key)) { $byDay[$key]=New-Object System.Collections.Generic.List[string] }
            $byDay[$key].Add((@{at=$row.at.ToString('o');used=$row.used;reset=$row.reset;segment=$row.seg} | ConvertTo-Json -Compress))
        }
        foreach ($kv in $byDay.GetEnumerator()) {
            $parts=$kv.Key.Split('|')
            $hDir="$dir\account-usage-history\$($parts[0])"
            $null=New-Item -ItemType Directory -Path $hDir -Force
            [IO.File]::WriteAllLines("$hDir\$($parts[1]).jsonl",$kv.Value,$utf8NoBom)
        }
        return $dir
    }
    function Run-R21Upload([string]$dir,[string]$key,[DateTimeOffset]$at,[hashtable]$receipts=$null) {
        $localExe=Join-Path $dir (Split-Path -Leaf $exe)
        return (& { $tmp=$dir; $exe=$localExe; Invoke-WorkerScan upload $true @{kind='upload';key=$key;at=$at.UtcTicks;ledger=$true} $receipts })
    }
    function Wrap-R21V3($snap,[DateTimeOffset]$at,[string]$prevHash=$null) {
        $copy=$codec.DeserializeObject($codec.Serialize($snap))
        $copy['format']='codex-bar-sync'; $copy['v']=3; $copy['accountHash']=$acctHash
        $copy['memberId']='peer-r21'; $copy['nickname']='Peer R21'; $copy['bucketSeconds']=300; $copy['retentionDays']=90
        $wire=$sync.GetMethod('UploadBody',$flags).Invoke($null,@($copy,$at.ToUnixTimeSeconds(),$wireKey,'grp-r21','peer-r21',$prevHash,$false))
        if ($null -eq $wire) { return @{ Wire=$null; Peer=$null } }
        $peer=$sync.GetMethod('Decrypt',$flags).Invoke($null,@($wire.blob,$wireKey,'grp-r21','peer-r21',$acctHash))
        [void]$sync.GetMethod('AttachPaid',$flags).Invoke($null,@($peer,$wire.blob,$wire.paidBlob,$wireKey,'grp-r21','peer-r21'))
        $peer['relayUpdatedAt']=$at.ToUniversalTime().ToString('o')
        $peer['scanBinding']=[Convert]::ToBase64String([Security.Cryptography.SHA256]::Create().ComputeHash($utf8NoBom.GetBytes($wire.blob+'|'+$wire.paidBlob))).Replace('+','-').Replace('/','_').TrimEnd('=')
        return @{ Wire=$wire; Peer=$peer }
    }
    function Sum-R21Tokens($snap) {
        if (!$snap.buckets -or $snap.buckets.Count -eq 0) { return 0L }
        return [long](($snap.buckets | ForEach-Object { [long]$_[2] + [long]$_[6] } | Measure-Object -Sum).Sum)
    }
    function Test-R21IntervalBlocked($snap,[DateTimeOffset]$start,[DateTimeOffset]$end) {
        $g=$sync.GetMethod('CalibrationGaps',$flags).Invoke($null,@($codec.DeserializeObject('{}')))
        [void]$sync.GetMethod('AddPeerGaps',$flags).Invoke($null,@($snap,$g))
        return [bool]$missingFn.Invoke($null,@($g,$start.UtcTicks,$end.UtcTicks))
    }

    # W1: Synthetic responses between the reported page boundaries. The last
    # two counters and all four charges in the affected slot are exact.
    $w1Hist=@()
    $weekStarts=@(
        (New-R21Bjt 10 21 17 0 0),(New-R21Bjt 10 28 17 0 0),(New-R21Bjt 11 4 12 0 0),
        (New-R21Bjt 11 11 12 0 0),(New-R21Bjt 11 18 12 0 0),(New-R21Bjt 11 25 12 0 0),
        (New-R21Bjt 12 2 12 0 0),(New-R21Bjt 12 9 12 0 0),(New-R21Bjt 12 15 12 0 0)
    )
    $weekResets=@()
    for ($wi=0;$wi -lt $weekStarts.Count;$wi++) {
        $ws=$weekStarts[$wi]
        $res=[long]$ws.AddDays(7).ToUnixTimeSeconds()
        $weekResets+=$res
        $seg="w$wi"
        $w1Hist+=@{at=$ws;used=10;reset=$res;seg=$seg}
        $w1Hist+=@{at=$ws.AddDays(6).AddHours(23);used=50;reset=$res;seg=$seg}
    }
    $scanW1=New-R21Bjt 12 15 13 30 0
    $w1Dir=Seed-R21Case 'w1-six-page-4082' $w1Hist
    $s1Id='019a0500-0000-7000-8000-000000000001'
    $pageIds=@($s1Id,'019a0500-0000-7000-8000-000000000002','019a0500-0000-7000-8000-000000000003','019a0500-0000-7000-8000-000000000004','019a0500-0000-7000-8000-000000000005','019a0500-0000-7000-8000-000000000006')
    $pageCounts=@(439,262,1088,688,1604,1)
    $pageLines=@(4000,2152,9158,5524,12184)
    $pageTotals=@(
        @(79499158,78170496,390631),@(123360459,121211392,605002),
        @(386749348,378834048,1441216),@(560275550,549052544,1958633),
        @(980648844,956884085,2732333),@(980784707,957019137,2732543)
    )
    $slotEvents=@(@(24,957,135863,135052,210),@(35,824,136909,135860,258),
                  @(47,482,137946,136870,409),@(58,289,60143,0,231))
    $filler='{"type":"response_item","payload":{}}'+"`n"
    $pageStarts=@((New-R21Bjt 10 21 17 59 21),(New-R21Bjt 10 24 16 14 38),(New-R21Bjt 10 24 20 24 1),(New-R21Bjt 11 4 14 33 37),(New-R21Bjt 11 19 10 21 48),(New-R21Bjt 12 15 13 13 35))
    function Get-WeekReset([DateTimeOffset]$t) {
        for ($i=$weekStarts.Count-1;$i -ge 0;$i--) { if ($t -ge $weekStarts[$i]) { return $weekResets[$i] } }
        return $weekResets[0]
    }
    $cumIn=0L; $cumCa=0L; $cumOut=0L; $globalOrd=0; $prevCutBytes=0L; $respNo=0
    for ($pi=0;$pi -lt 6;$pi++) {
        $sb=[Text.StringBuilder]::new(1048576)
        $metaAt=$pageStarts[$pi]
        $metaPayload=@{id=$s1Id;session_id=$s1Id;creator_account_id=$identity;account_scoped=$true;model_provider='openai';timestamp=$metaAt.ToString('o')}
        if ($pi -gt 0) {
            $metaPayload['history_mode']='paginated'
            $metaPayload['history_base']=@{thread_id=$pageIds[$pi-1];end_ordinal_exclusive=$globalOrd;end_byte_offset=$prevCutBytes}
        }
        [void]$sb.Append((@{timestamp=$metaAt.ToString('o');type='session_meta';payload=$metaPayload} | ConvertTo-Json -Depth 6 -Compress)).Append("`n")
        $n=$pageCounts[$pi]
        $baseT=if ($pi -eq 5) { New-R21Bjt 12 15 13 14 23 } else { $metaAt.AddSeconds(10) }
        if ($pi -eq 5 -and $globalOrd -ne 33018) { throw 'Incorrect global cut ordinal' }
        $stepMs=if ($pi -eq 4) { 1000 } else { 500 }
        $turnId="rt-p$pi"
        [void]$sb.Append(('{"timestamp":"'+$baseT.AddSeconds(-2).ToString('o')+'","type":"event_msg","payload":{"type":"task_started","root_turn_id":"'+$turnId+'","turn_id":"'+$turnId+'"}}'+"`n"))
        for ($ri=0;$ri -lt $n;$ri++) {
            $respNo++
            $at=if ($pi -eq 2 -and $ri -gt 500) { (New-R21Bjt 11 4 12 32 43 241).AddMilliseconds(($ri-$n+1)*$stepMs) }
                elseif ($pi -eq 3 -and $ri -eq $n-1) { New-R21Bjt 11 19 10 21 5 606 }
                elseif ($pi -eq 4 -and $ri -eq $n-1) { New-R21Bjt 12 15 13 3 9 899 }
                elseif ($pi -eq 4 -and $ri -ge 800) { (New-R21Bjt 11 22 15 0 0).AddMilliseconds(($ri-800)*$stepMs) }
                elseif ($pi -eq 5) { New-R21Bjt 12 15 13 14 $slotEvents[0][0] $slotEvents[0][1] }
                else { $baseT.AddMilliseconds($ri * $stepMs) }
            $remaining=$n-$ri
            $dIn=[math]::Floor(($pageTotals[$pi][0]-$cumIn)/$remaining)
            $dCa=[math]::Floor(($pageTotals[$pi][1]-$cumCa)/$remaining)
            $dOut=[math]::Floor(($pageTotals[$pi][2]-$cumOut)/$remaining)
            if ($pi -eq 4 -and $remaining -eq 2) {
                $dIn=980648844-135055-$cumIn; $dCa=956884085-134454-$cumCa; $dOut=2732333-694-$cumOut
            }
            if ($pi -eq 4 -and $remaining -eq 1) {
                $padding=12180-($sb.ToString().Split("`n").Length-1)
                [void]$sb.Append($filler*$padding)
            }
            if ($pi -eq 5) { [void]$sb.Append($filler*14) }
            $cumIn+=$dIn; $cumCa+=$dCa; $cumOut+=$dOut
            $tot=$cumIn+$cumOut; $lst=$dIn+$dOut
            $res=Get-WeekReset $at
            $tsRec=$at.AddMilliseconds(-50).ToString('o'); $tsCnt=$at.ToString('o')
            [void]$sb.Append(('{"timestamp":"'+$tsRec+'","type":"token_usage_record","payload":{"thread_id":"'+$s1Id+'","root_turn_id":"'+$turnId+'","response_id":"resp-'+$respNo+'","model":"gpt-6.3-astra","usage":{"input_tokens":'+$dIn+',"cached_input_tokens":'+$dCa+',"output_tokens":'+$dOut+',"total_tokens":'+$lst+'}}}'+"`n"))
            [void]$sb.Append(('{"timestamp":"'+$tsCnt+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":'+$cumIn+',"cached_input_tokens":'+$cumCa+',"output_tokens":'+$cumOut+',"reasoning_output_tokens":0,"total_tokens":'+$tot+'},"last_token_usage":{"input_tokens":'+$dIn+',"cached_input_tokens":'+$dCa+',"output_tokens":'+$dOut+',"reasoning_output_tokens":0,"total_tokens":'+$lst+'}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":20,"window_minutes":10080,"resets_at":'+$res+'}}}}'+"`n"))
            # Isolated unknown compaction on Page 3 stays unassigned.
            if ($pi -eq 2 -and $ri -eq 500) {
                $uAt=New-R21Bjt 10 30 14 57 25
                [void]$sb.Append(('{"timestamp":"'+$uAt.AddSeconds(-2).ToString('o')+'","type":"event_msg","payload":{"type":"task_started","root_turn_id":"rt-unk3","turn_id":"rt-unk3"}}'+"`n"))
                [void]$sb.Append(('{"timestamp":"'+$uAt.AddMilliseconds(-20).ToString('o')+'","type":"token_usage_record","payload":{"thread_id":"'+$s1Id+'","root_turn_id":"rt-unk3","response_id":"resp-unk-p3","model":"gpt-6.3-astra","usage":{"input_tokens":391612,"cached_input_tokens":391424,"output_tokens":5337,"total_tokens":396949}}}'+"`n"))
                [void]$sb.Append(('{"timestamp":"'+$uAt.AddMilliseconds(-10).ToString('o')+'","type":"compacted","payload":{}}'+"`n"))
                [void]$sb.Append(('{"timestamp":"'+$uAt.ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":'+$cumIn+',"cached_input_tokens":'+$cumCa+',"output_tokens":'+$cumOut+',"reasoning_output_tokens":0,"total_tokens":'+$tot+'},"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":0}},"rate_limits":null}}'+"`n"))
                [void]$sb.Append(('{"timestamp":"'+$uAt.AddSeconds(2).ToString('o')+'","type":"event_msg","payload":{"type":"task_started","root_turn_id":"'+$turnId+'","turn_id":"'+$turnId+'"}}'+"`n"))
            }
            # Bracketed compaction on Page 5 is later assigned by turn.
            if ($pi -eq 4 -and $ri -eq 800) {
                $tAt=$at.AddMilliseconds(100)
                [void]$sb.Append(('{"timestamp":"'+$tAt.AddMilliseconds(-20).ToString('o')+'","type":"token_usage_record","payload":{"thread_id":"'+$s1Id+'","root_turn_id":"'+$turnId+'","response_id":"resp-turn-p5","model":"gpt-6.3-astra","usage":{"input_tokens":450134,"cached_input_tokens":14976,"output_tokens":2467,"total_tokens":452601}}}'+"`n"))
                [void]$sb.Append(('{"timestamp":"'+$tAt.AddMilliseconds(-10).ToString('o')+'","type":"compacted","payload":{}}'+"`n"))
                [void]$sb.Append(('{"timestamp":"'+$tAt.ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":'+$cumIn+',"cached_input_tokens":'+$cumCa+',"output_tokens":'+$cumOut+',"reasoning_output_tokens":0,"total_tokens":'+$tot+'},"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":0}},"rate_limits":null}}'+"`n"))
            }
        }
        if ($pi -lt 5) {
            $padding=$pageLines[$pi]-($sb.ToString().Split("`n").Length-1)
            [void]$sb.Append($filler*$padding)
            $cutStr=$sb.ToString()
            $localCutLines=$cutStr.Split("`n").Length - 1
            $prevCutBytes=$utf8NoBom.GetByteCount($cutStr)
            $globalOrd+=$localCutLines
            $fullStr=if ($pi -eq 4) { $cutStr + $filler*8 } else { $cutStr }
            $fname="rollout-$($metaAt.ToString('yyyy-MM-ddTHH-mm-ss'))-$($pageIds[$pi]).jsonl.zst"
            $zPath=Join-Path "$w1Dir\home\archived_sessions" $fname
            [IO.File]::WriteAllBytes($zPath,(New-R21ZstRaw $fullStr))
            if ($pi -eq 4) {
                $p5PlainPath=Join-Path "$w1Dir\home\sessions" ("rollout-$($metaAt.ToString('yyyy-MM-ddTHH-mm-ss'))-$($pageIds[$pi]).jsonl")
                [IO.File]::WriteAllText($p5PlainPath,$fullStr,$utf8NoBom)
            }
        } else {
            # Add 3 more responses in the 13:10 slot on Page 6 (total 4 in 13:10 slot)
            for ($k=1;$k -le 3;$k++) {
                $respNo++
                $sec,$ms,$dIn,$dCa,$dOut=$slotEvents[$k]
                $at=New-R21Bjt 12 15 13 14 $sec $ms
                $cumIn+=$dIn; $cumCa+=$dCa; $cumOut+=$dOut
                $tot=$cumIn+$cumOut; $lst=$dIn+$dOut; $res=Get-WeekReset $at
                [void]$sb.Append(('{"timestamp":"'+$at.AddMilliseconds(-50).ToString('o')+'","type":"token_usage_record","payload":{"thread_id":"'+$s1Id+'","root_turn_id":"'+$turnId+'","response_id":"resp-'+$respNo+'","model":"gpt-6.3-astra","usage":{"input_tokens":'+$dIn+',"cached_input_tokens":'+$dCa+',"output_tokens":'+$dOut+',"total_tokens":'+$lst+'}}}'+"`n"))
                [void]$sb.Append(('{"timestamp":"'+$at.ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":'+$cumIn+',"cached_input_tokens":'+$cumCa+',"output_tokens":'+$cumOut+',"reasoning_output_tokens":0,"total_tokens":'+$tot+'},"last_token_usage":{"input_tokens":'+$dIn+',"cached_input_tokens":'+$dCa+',"output_tokens":'+$dOut+',"reasoning_output_tokens":0,"total_tokens":'+$lst+'}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":20,"window_minutes":10080,"resets_at":'+$res+'}}}}'+"`n"))
            }
            $p6Path=Join-Path "$w1Dir\home\sessions" ("rollout-$($metaAt.ToString('yyyy-MM-ddTHH-mm-ss'))-$($pageIds[5]).jsonl")
            [IO.File]::WriteAllText($p6Path,$sb.ToString(),$utf8NoBom)
        }
    }
    $expectedW1Total=983381177L+471969L+452601L
    # Read the exact same events without a usable page-5 reference first.
    $legacyDir=Seed-R21Case 'w1-unresolved' $w1Hist
    foreach ($folder in 'sessions','archived_sessions') {
        Get-ChildItem -LiteralPath "$w1Dir\home\$folder" -File | Copy-Item -Destination "$legacyDir\home\$folder"
    }
    $unresolved=Join-Path "$legacyDir\home\sessions" (Split-Path -Leaf $p6Path)
    [IO.File]::WriteAllText($unresolved,[IO.File]::ReadAllText($p6Path).Replace($pageIds[4],'unavailable'),$utf8NoBom)
    $oldUp=Run-R21Upload $legacyDir $acctKey $scanW1
    $w1Up=Run-R21Upload $w1Dir $acctKey $scanW1
    $w1Recv=(Wrap-R21V3 $w1Up.snapshot $scanW1).Peer
    if ((Sum-R21Tokens $w1Up.snapshot) -ne $expectedW1Total -or (Sum-R21Tokens $w1Recv) -ne $expectedW1Total -or
        $w1Recv.gapInfo.ContainsKey('openUntil') -or $w1Recv.gapInfo.ContainsKey('ranges') -or
        $w1Recv.gapInfo.slots.Count -ne 1 -or $w1Recv.partialDays.Count -ne 1) {
        throw "W1 6-page 4082-response chain failed: sum=$(Sum-R21Tokens $w1Recv) exp=$expectedW1Total partial=$($w1Recv.partialDays.Count) open=$($w1Recv.gapInfo.openUntil)"
    }
    # Verify rules=24, Page 6 opening HasBaseline=false, 10-30 stays reason=source, 11-22 is reason=turn in SQLite!
    $w1Db=(Get-ChildItem -LiteralPath $w1Dir -Filter 'machine-usage.*.v1.sqlite' | Select-Object -First 1).FullName
    $dbCheck=[Activator]::CreateInstance($ledgerDbType,@($w1Db,$true))
    try {
        $st=$dbCheck.Prepare('SELECT rules FROM meta')
        try { if (!$st.Step() -or $st.Int(0) -ne 24) { throw 'W1 expected rules=24' } } finally { $st.Dispose() }
        $st=$dbCheck.Prepare('SELECT payload FROM events WHERE at=?').Bind((New-R21Bjt 12 15 13 14 24 957).UtcTicks)
        try {
            if (!$st.Step()) { throw 'W1 missing first event on page 6' }
            $entry=$ledgerEntryFn.Invoke($null,@(,[byte[]]$st.Blob(0)))
            if ($entry.HasBaseline -or $entry.Usage.Total -ne 136073) { throw 'W1 changed the opening response' }
        } finally { $st.Dispose() }
        $st=$dbCheck.Prepare("SELECT count(*) FROM events WHERE reason='source' AND owner IS NULL")
        try { if (!$st.Step() -or $st.Int(0) -ne 1) { throw 'W1 expected 1 unconfirmed source compaction' } } finally { $st.Dispose() }
        $st=$dbCheck.Prepare("SELECT count(*) FROM events WHERE reason='turn' AND owner=?")
        [void]$st.Bind($acctKey)
        try { if (!$st.Step() -or $st.Int(0) -ne 1) { throw 'W1 expected 1 turn-attributed compaction' } } finally { $st.Dispose() }
    } finally { $dbCheck.Dispose() }

    # W1b: Gap-only v3 re-upload trigger when Rule 20 open gap clears to Rule 21 (buckets identical, only gaps change!).
    $e1Slot=[long]([Math]::Floor((New-R21Bjt 12 15 13 14 24).ToUnixTimeSeconds()/300)*300)
    $simOldWrap=Wrap-R21V3 $oldUp.snapshot $scanW1
    $nCharges=0; $slotTotal=0
    foreach ($row in $w1Recv.buckets) {
        if ($row[0] -eq $e1Slot) { $nCharges+=$row[7]; $slotTotal+=$row[2]+$row[6] }
    }
    if ($nCharges -ne 4 -or $slotTotal -ne 471969) { throw 'W1 changed the four charges in the 13:10 slot' }
    if ($simOldWrap.Peer.gapInfo.openUntil -ne $e1Slot -or
        $codec.Serialize($oldUp.snapshot.buckets) -cne $codec.Serialize($w1Up.snapshot.buckets)) {
        throw 'W1b the unavailable page reference must affect protection only'
    }
    $reupWrap=Wrap-R21V3 $w1Up.snapshot $scanW1 $simOldWrap.Wire.contentHash
    if ($null -eq $reupWrap.Wire -or $reupWrap.Wire.contentHash -eq $simOldWrap.Wire.contentHash -or
        $reupWrap.Peer.scanBinding -eq $simOldWrap.Peer.scanBinding) {
        throw 'W1b gap-only clearance did not trigger v3 contentHash / scanBinding update'
    }
    foreach ($range in @(
        @(4,8,29,10,3),@(4,13,23,21,49),@(5,12,55,23,58),@(6,0,0,8,59),
        @(6,19,55,23,58),@(7,0,0,0,31),@(7,12,47,13,22),@(10,0,39,0,48),
        @(12,21,50,23,58),@(13,0,0,0,57),@(14,22,45,23,54),@(15,0,1,0,49))) {
        $day,$h1,$m1,$h2,$m2=$range
        $start=New-R21Bjt 12 $day $h1 $m1 0
        $end=New-R21Bjt 12 $day $h2 $m2 59
        if (!(Test-R21IntervalBlocked $simOldWrap.Peer $start $end) -or
             (Test-R21IntervalBlocked $reupWrap.Peer $start $end)) { throw "W1b stale receiver protection for $start" }
    }

    # A previously indexed plain file may disappear before the complete archive
    # arrives. A matching prefix is not a competing cut. A different response
    # of the same length is, even though every offset and token total agrees.
    $early=Seed-R21Case 'early-parent' $w1Hist
    $earlyPath=Join-Path "$early\home\sessions" (Split-Path -Leaf $p5PlainPath)
    $earlyText=([IO.File]::ReadAllLines($p5PlainPath)[0..2299] -join [char]10)+[char]10
    [IO.File]::WriteAllText($earlyPath,$earlyText,$utf8NoBom)
    $earlyExe=Join-Path $early (Split-Path -Leaf $exe)
    if ($Rule21Helper) { Copy-Item -LiteralPath $Rule21Helper -Destination $earlyExe -Force }
    $null=Run-R21Upload $early $acctKey $scanW1
    Remove-Item -LiteralPath $earlyPath
    Get-ChildItem -LiteralPath "$w1Dir\home\archived_sessions" -File | Copy-Item -Destination "$early\home\archived_sessions"
    Copy-Item -LiteralPath $p6Path -Destination "$early\home\sessions"
    $receipts=@{}
    if ($Rule21Helper) {
        $before=Run-R21Upload $early $acctKey $scanW1 $receipts
        if ($before.snapshot.gapInfo.openUntil -ne $e1Slot) { throw 'Expected rule 21 to reject the earlier retained copy' }
        Copy-Item -LiteralPath $exe -Destination $earlyExe -Force
    }
    foreach ($pass in 1..2) {
        $after=Run-R21Upload $early $acctKey $scanW1 $receipts
        $peer=(Wrap-R21V3 $after.snapshot $scanW1).Peer
        if ($peer.gapInfo.ContainsKey('openUntil') -or $peer.gapInfo.ContainsKey('ranges') -or
            $peer.gapInfo.slots.Count -ne 1 -or $peer.partialDays.Count -ne 1 -or
            $codec.Serialize($peer.buckets) -cne $codec.Serialize($w1Recv.buckets)) {
            throw "Earlier retained page prefix blocked a complete archive or changed usage on scan $pass (partial=$($peer.partialDays.Count))"
        }
    }
    # A nearly complete copy can contain the anchor yet end just before the
    # cut. It must still match every observed response in the complete page.
    $lines=[IO.File]::ReadAllLines($p5PlainPath)
    foreach ($last in 12180,12181) {
        $almost=($lines[0..$last] -join [char]10)+[char]10
        [IO.File]::WriteAllText($earlyPath,$almost,$utf8NoBom)
        $near=(Wrap-R21V3 (Run-R21Upload $early $acctKey $scanW1 $receipts).snapshot $scanW1).Peer
        if ($near.gapInfo.ContainsKey('openUntil') -or $near.gapInfo.ContainsKey('ranges') -or
            $near.gapInfo.slots.Count -ne 1 -or $near.partialDays.Count -ne 1 -or
            $codec.Serialize($near.buckets) -cne $codec.Serialize($w1Recv.buckets)) {
            throw "Almost complete copy at line $($last+1) blocked the archived cut"
        }
    }
    # Same response ID and amounts but a different model in the last record,
    # before the matching token_count appears. Its details cannot be ignored.
    $pendingLines=$lines[0..12180]
    $pendingLines[-1]=$pendingLines[-1].Replace('gpt-6.3-astra','gpt-6.2-astra')
    [IO.File]::WriteAllText($earlyPath,($pendingLines -join [char]10)+[char]10,$utf8NoBom)
    $pendingConflict=Run-R21Upload $early $acctKey $scanW1
    if ((Wrap-R21V3 $pendingConflict.snapshot $scanW1).Peer.gapInfo.openUntil -ne $e1Slot) {
        throw 'An unfinished response conflicting with the archived model was ignored'
    }
    # Restore the actual disputed response. Truncating before it would leave
    # the previous generation as the last evidence for this part of the page.
    [IO.File]::WriteAllText($earlyPath,($lines[0..12180] -join [char]10)+[char]10,$utf8NoBom)
    $restored=(Wrap-R21V3 (Run-R21Upload $early $acctKey $scanW1).snapshot $scanW1).Peer
    if ($restored.gapInfo.ContainsKey('openUntil') -or $restored.gapInfo.ContainsKey('ranges') -or
        $restored.gapInfo.slots.Count -ne 1 -or $codec.Serialize($restored.buckets) -cne $codec.Serialize($w1Recv.buckets)) {
        throw 'Correcting the conflicting model failed to clear the isolated page conflict'
    }
    $changed=[regex]::new('"response_id":"resp-').Replace($earlyText,'"response_id":"diff-',1)
    [IO.File]::WriteAllText($earlyPath,$changed,$utf8NoBom)
    $bad=Run-R21Upload $early $acctKey $scanW1
    if ((Wrap-R21V3 $bad.snapshot $scanW1).Peer.gapInfo.openUntil -ne $e1Slot) {
        throw 'A same-length contradictory parent response failed to protect the page boundary'
    }

    # W2: E5 compressed .jsonl.zst fork parent (compressed << cut bytes) + plain & zst +1 byte negative controls!
    $w2Reset=$weekResets[-1]
    $w2Hist=@(@{at=(New-R21Bjt 12 15 12 0 0);used=20;reset=$w2Reset;seg='s1'},@{at=(New-R21Bjt 12 15 13 20 0);used=25;reset=$w2Reset;seg='s1'})
    foreach ($mode in @('zst-ok','both-ok','plain-byte-plus1','zst-byte-plus1')) {
        $fDir=Seed-R21Case ("w2-e5-$mode") $w2Hist
        $fpId='019a0500-0000-7000-8000-0000000000e5'
        $fcId='019a0500-0000-7000-8000-0000000000e6'
        $pPre=(@{timestamp=(New-R21Bjt 12 15 12 10 0).ToString('o');type='session_meta';payload=@{id=$fpId;session_id=$fpId;creator_account_id=$identity;account_scoped=$true;model_provider='openai'}} | ConvertTo-Json -Depth 6 -Compress)+"`n"+
            ('{"timestamp":"'+(New-R21Bjt 12 15 12 11 0).ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":200000,"cached_input_tokens":190000,"output_tokens":500,"reasoning_output_tokens":0,"total_tokens":200500},"last_token_usage":{"input_tokens":200000,"cached_input_tokens":190000,"output_tokens":500,"reasoning_output_tokens":0,"total_tokens":200500}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":20,"window_minutes":10080,"resets_at":'+$w2Reset+'}}}}'+"`n")
        $padPre='{"type":"response_item","payload":{"pad":"'; $padSuf='"}}'+"`n"; $padLen=30000
        $pSuffix='{"type":"response_item","payload":{"after":true}}'+"`n"
        $pCut=$pPre+$padPre+(' ' * $padLen)+$padSuf
        $cutOrd=$pCut.Split("`n").Length - 1
        $cutBytes=$utf8NoBom.GetByteCount($pCut)
        $zstBytes=New-R21ZstRle ($pPre+$padPre) $padLen ($padSuf+$pSuffix)
        if ($zstBytes.Length -ge $cutBytes) { throw 'W2 zst frame must be smaller than uncompressed cut' }
        if ($mode -like 'zst*' -or $mode -eq 'both-ok') {
            [IO.File]::WriteAllBytes("$fDir\home\archived_sessions\rollout-2026-12-15T12-10-00-$fpId.jsonl.zst",$zstBytes)
        }
        if ($mode -like 'plain*' -or $mode -eq 'both-ok') {
            [IO.File]::WriteAllText("$fDir\home\sessions\rollout-2026-12-15T12-10-00-$fpId.jsonl",($pCut+$pSuffix),$utf8NoBom)
        }
        $useBytes=if ($mode -like '*plus1') { $cutBytes + 1 } else { $cutBytes }
        $childText=(@{timestamp=(New-R21Bjt 12 15 12 30 0).ToString('o');type='session_meta';payload=@{id=$fcId;session_id=$fcId;forked_from_id=$fpId;creator_account_id=$identity;account_scoped=$true;model_provider='openai';history_mode='paginated';history_base=@{thread_id=$fpId;end_ordinal_exclusive=$cutOrd;end_byte_offset=$useBytes}}} | ConvertTo-Json -Depth 6 -Compress)+"`n"+
            ('{"timestamp":"'+(New-R21Bjt 12 15 12 31 0).ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":210000,"cached_input_tokens":195000,"output_tokens":600,"reasoning_output_tokens":0,"total_tokens":210600},"last_token_usage":{"input_tokens":10000,"cached_input_tokens":5000,"output_tokens":100,"reasoning_output_tokens":0,"total_tokens":10100}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":22,"window_minutes":10080,"resets_at":'+$w2Reset+'}}}}'+"`n")
        [IO.File]::WriteAllText("$fDir\home\sessions\rollout-2026-12-15T12-30-00-$fcId.jsonl",$childText,$utf8NoBom)
        $fRecv=(Wrap-R21V3 (Run-R21Upload $fDir $acctKey $scanW1).snapshot $scanW1).Peer
        $expectClean=$mode -like '*-ok'
        if ($expectClean) {
            if ($fRecv.partialDays.Count -ne 0 -or (Sum-R21Tokens $fRecv) -ne 210600) { throw "W2 E5 positive '$mode' failed" }
        } else {
            if (!$fRecv.ContainsKey('gapInfo') -or !$fRecv.gapInfo.ContainsKey('openUntil')) { throw "W2 E5 negative '$mode' failed to stay hard open" }
        }
    }

    # W3: Repeated first readings across an empty page.
    $w3Reset=(New-R21Bjt 12 14 10 0 0).ToUnixTimeSeconds()
    $w3Hist=@(
        @{at=(New-R21Bjt 12 8 18 0 0);used=10;reset=$w3Reset;seg='s1'},@{at=(New-R21Bjt 12 8 18 20 0);used=12;reset=$w3Reset;seg='s1'},
        @{at=(New-R21Bjt 12 11 9 40 0);used=15;reset=$w3Reset;seg='s2'},@{at=(New-R21Bjt 12 11 10 0 0);used=16;reset=$w3Reset;seg='s2'}
    )
    $w3Dir=Seed-R21Case 'w3-empty-replay' $w3Hist
    $s2Id='019a0500-0000-7000-8000-000000000201'
    $s2P2='019a0500-0000-7000-8000-000000000202'
    $s2P3='019a0500-0000-7000-8000-000000000203'
    $s2P4='019a0500-0000-7000-8000-000000000204'
    $r4At=New-R21Bjt 12 8 18 9 14
    $e4At=New-R21Bjt 12 11 9 49 50
    $e3At=New-R21Bjt 12 11 9 53 17
    $s2p1Text=(@{timestamp=(New-R21Bjt 12 8 18 0 0).ToString('o');type='session_meta';payload=@{id=$s2Id;session_id=$s2Id;creator_account_id=$identity;account_scoped=$true;model_provider='openai'}} | ConvertTo-Json -Depth 6 -Compress)+"`n"+
        ('{"timestamp":"'+$r4At.AddSeconds(-10).ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":25019581,"cached_input_tokens":24215808,"output_tokens":149299,"reasoning_output_tokens":0,"total_tokens":25168880},"last_token_usage":{"input_tokens":25019581,"cached_input_tokens":24215808,"output_tokens":149299,"reasoning_output_tokens":0,"total_tokens":25168880}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":10,"window_minutes":10080,"resets_at":'+$w3Reset+'}}}}'+"`n")+
        ('{"timestamp":"'+$r4At.ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":25208609,"cached_input_tokens":24404224,"output_tokens":149797,"reasoning_output_tokens":0,"total_tokens":25358406},"last_token_usage":{"input_tokens":189028,"cached_input_tokens":188416,"output_tokens":498,"reasoning_output_tokens":0,"total_tokens":189526}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":11,"window_minutes":10080,"resets_at":'+$w3Reset+'}}}}'+"`n")
    $s2p1Ord=$s2p1Text.Split("`n").Length - 1; $s2p1Bytes=$utf8NoBom.GetByteCount($s2p1Text)
    [IO.File]::WriteAllBytes("$w3Dir\home\archived_sessions\rollout-2026-12-08T18-00-00-$s2Id.jsonl.zst",(New-R21ZstRaw $s2p1Text))
    $s2p2Head=(@{timestamp=$e4At.AddSeconds(-30).ToString('o');type='session_meta';payload=@{id=$s2Id;session_id=$s2Id;creator_account_id=$identity;account_scoped=$true;model_provider='openai';history_mode='paginated';history_base=@{thread_id=$s2Id;end_ordinal_exclusive=$s2p1Ord;end_byte_offset=$s2p1Bytes}}} | ConvertTo-Json -Depth 6 -Compress)+"`n"+
        '{"type":"response_item","payload":{}}'+"`n"+'{"type":"response_item","payload":{}}'+"`n"+'{"type":"response_item","payload":{}}'+"`n"
    $s2p2Ord=$s2p1Ord+4; $s2p2Bytes=$utf8NoBom.GetByteCount($s2p2Head)
    $s2p2Full=$s2p2Head+('{"timestamp":"'+$e4At.ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":25208609,"cached_input_tokens":24404224,"output_tokens":149797,"reasoning_output_tokens":0,"total_tokens":25358406},"last_token_usage":{"input_tokens":189028,"cached_input_tokens":188416,"output_tokens":498,"reasoning_output_tokens":0,"total_tokens":189526}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":15,"window_minutes":10080,"resets_at":'+$w3Reset+'}}}}'+"`n")
    [IO.File]::WriteAllText("$w3Dir\home\sessions\rollout-2026-12-11T09-49-00-$s2P2.jsonl",$s2p2Full,$utf8NoBom)
    $s2p3Text=(@{timestamp=$e3At.AddSeconds(-40).ToString('o');type='session_meta';payload=@{id=$s2Id;session_id=$s2Id;creator_account_id=$identity;account_scoped=$true;model_provider='openai';history_mode='paginated';history_base=@{thread_id=$s2P2;end_ordinal_exclusive=$s2p2Ord;end_byte_offset=$s2p2Bytes}}} | ConvertTo-Json -Depth 6 -Compress)+"`n"+
        '{"type":"response_item","payload":{}}'+"`n"+'{"type":"response_item","payload":{}}'+"`n"+'{"type":"response_item","payload":{}}'+"`n"
    $s2p3Ord=$s2p2Ord+4; $s2p3Bytes=$utf8NoBom.GetByteCount($s2p3Text)
    [IO.File]::WriteAllBytes("$w3Dir\home\archived_sessions\rollout-2026-12-11T09-52-00-$s2P3.jsonl.zst",(New-R21ZstRaw $s2p3Text))
    $s2p4Text=(@{timestamp=$e3At.AddSeconds(-20).ToString('o');type='session_meta';payload=@{id=$s2Id;session_id=$s2Id;creator_account_id=$identity;account_scoped=$true;model_provider='openai';history_mode='paginated';history_base=@{thread_id=$s2P3;end_ordinal_exclusive=$s2p3Ord;end_byte_offset=$s2p3Bytes}}} | ConvertTo-Json -Depth 6 -Compress)+"`n"+
        ('{"timestamp":"'+$e3At.ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":25208609,"cached_input_tokens":24404224,"output_tokens":149797,"reasoning_output_tokens":0,"total_tokens":25358406},"last_token_usage":{"input_tokens":189028,"cached_input_tokens":188416,"output_tokens":498,"reasoning_output_tokens":0,"total_tokens":189526}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":16,"window_minutes":10080,"resets_at":'+$w3Reset+'}}}}'+"`n")
    [IO.File]::WriteAllText("$w3Dir\home\sessions\rollout-2026-12-11T09-53-00-$s2P4.jsonl",$s2p4Text,$utf8NoBom)
    [IO.File]::WriteAllBytes("$w3Dir\home\archived_sessions\rollout-2026-12-11T09-53-00-$s2P4.jsonl.zst",(New-R21ZstRaw $s2p4Text))
    # Seed the four legacy receipts in a separate ledger, without page links.
    # The upgraded worker must retire both replay receipts on the first upload.
    $w3Old=Seed-R21Case 'w3-legacy-receipts' $w3Hist
    $i=0
    foreach ($page in $s2p1Text,$s2p2Full,$s2p3Text,$s2p4Text) {
        $i++
        [IO.File]::WriteAllText("$w3Old\home\sessions\legacy-$i.jsonl",$page.Replace('"history_base"','"legacy_base"'),$utf8NoBom)
    }
    $receipts=@{}
    $before=Run-R21Upload $w3Old $acctKey $scanW1 $receipts
    if ((Sum-R21Tokens $before.snapshot) -ne 25737458 -or $receipts.checkpoint.Length -ne 129) {
        throw 'W3 legacy fixture must include two separately billed replays'
    }
    $after=Run-R21Upload $w3Dir $acctKey $scanW1 $receipts
    $again=Run-R21Upload $w3Dir $acctKey $scanW1 $receipts
    if ($after.slots.Count -or $again.slots.Count -or $after.echoes.Length -ne 128 -or
        $receipts.checkpoint.Length -ne 65 -or $after.hash -cne $again.hash -or $after.echoes -cne $again.echoes) {
        throw 'W3 replay corrections must cover legacy receipts and survive a worker restart'
    }
    $w3Recv=(Wrap-R21V3 $after.snapshot $scanW1).Peer
    if ((Sum-R21Tokens $w3Recv) -ne 25358406 -or $w3Recv.gapInfo.ContainsKey('openUntil') -or !$w3Recv.gapInfo.ContainsKey('ranges')) {
        throw "W3 E3/E4 empty-page replay failed: sum=$(Sum-R21Tokens $w3Recv) open=$($w3Recv.gapInfo.openUntil) ranges=$($w3Recv.gapInfo.ranges.Count)"
    }
    # Add a matching copy containing only the first response of the first page.
    $shortP1=($s2p1Text.Split([char]10)[0..1] -join [char]10)+[char]10
    [IO.File]::WriteAllText("$w3Dir\home\sessions\rollout-2026-12-08T18-00-00-$s2Id.jsonl",$shortP1,$utf8NoBom)
    $withCopy=Run-R21Upload $w3Dir $acctKey $scanW1 $receipts
    if ($withCopy.hash -cne $again.hash -or $withCopy.echoes -cne $again.echoes -or (Sum-R21Tokens $withCopy.snapshot) -ne 25358406) {
        throw "W3 matching partial copy reintroduced previously corrected replays: $(Sum-R21Tokens $withCopy.snapshot)"
    }

    # W4: Cross-account switch between Page 5 and Page 6 keeps bounded gap protecting BOTH A and B (no open prefix, no clearing)!
    $swHist=@(
        @{at=(New-R21Bjt 12 15 12 50 0);used=25;reset=$w2Reset;seg='s1'},
        @{at=(New-R21Bjt 12 15 13 5 0);used=25;reset=$w2Reset;seg='s1'},
        @{at=(New-R21Bjt 12 15 13 8 0);used=10;reset=($w2Reset+3600);seg='sb';acctHash=$acctHashB},
        @{at=(New-R21Bjt 12 15 13 9 0);used=10;reset=($w2Reset+3600);seg='sb';acctHash=$acctHashB},
        @{at=(New-R21Bjt 12 15 13 12 0);used=26;reset=$w2Reset;seg='s2'},
        @{at=(New-R21Bjt 12 15 13 20 0);used=27;reset=$w2Reset;seg='s2'}
    )
    $w4Dir=Seed-R21Case 'w4-acct-switch' $swHist
    $swP1='019a0500-0000-7000-8000-000000000401'
    $swP2='019a0500-0000-7000-8000-000000000402'
    $sw1Text=(@{timestamp=(New-R21Bjt 12 15 13 0 0).ToString('o');type='session_meta';payload=@{id=$swP1;session_id=$swP1;creator_account_id=$identity;account_scoped=$true;model_provider='openai'}} | ConvertTo-Json -Depth 6 -Compress)+"`n"+
        ('{"timestamp":"'+(New-R21Bjt 12 15 13 3 9).ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"cached_input_tokens":1000,"output_tokens":200,"reasoning_output_tokens":0,"total_tokens":5200},"last_token_usage":{"input_tokens":5000,"cached_input_tokens":1000,"output_tokens":200,"reasoning_output_tokens":0,"total_tokens":5200}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":25,"window_minutes":10080,"resets_at":'+$w2Reset+'}}}}'+"`n")
    [IO.File]::WriteAllText("$w4Dir\home\sessions\rollout-2026-12-15T13-00-00-$swP1.jsonl",$sw1Text,$utf8NoBom)
    $sw2Text=(@{timestamp=(New-R21Bjt 12 15 13 13 0).ToString('o');type='session_meta';payload=@{id=$swP1;session_id=$swP1;creator_account_id=$identity;account_scoped=$true;model_provider='openai';history_mode='paginated';history_base=@{thread_id=$swP1;end_ordinal_exclusive=2;end_byte_offset=$utf8NoBom.GetByteCount($sw1Text)}}} | ConvertTo-Json -Depth 6 -Compress)+"`n"+
        ('{"timestamp":"'+(New-R21Bjt 12 15 13 14 24).ToString('o')+'","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5800,"cached_input_tokens":1100,"output_tokens":230,"reasoning_output_tokens":0,"total_tokens":6030},"last_token_usage":{"input_tokens":800,"cached_input_tokens":100,"output_tokens":30,"reasoning_output_tokens":0,"total_tokens":830}},"rate_limits":{"limit_id":"codex","plan_type":"pro","primary":{"used_percent":26,"window_minutes":10080,"resets_at":'+$w2Reset+'}}}}'+"`n")
    [IO.File]::WriteAllText("$w4Dir\home\sessions\rollout-2026-12-15T13-13-00-$swP2.jsonl",$sw2Text,$utf8NoBom)
    $swUpA=Run-R21Upload $w4Dir $acctKey $scanW1
    [IO.File]::WriteAllText("$w4Dir\home\auth.json",('{"tokens":{"account_id":"'+$identityB+'","access_token":"r21-tok-b"}}'),$utf8NoBom)
    $swUpB=Run-R21Upload $w4Dir $acctKeyB $scanW1
    if ($swUpA.snapshot.gapInfo.ContainsKey('openUntil') -or !$swUpA.snapshot.gapInfo.ContainsKey('ranges') -or
        $swUpB.snapshot.gapInfo.ContainsKey('openUntil') -or !$swUpB.snapshot.gapInfo.ContainsKey('ranges') -or
        (Sum-R21Tokens $swUpA.snapshot) -ne 6030 -or (Sum-R21Tokens $swUpB.snapshot) -ne 0) {
        throw 'W4 cross-account switch between paginated pages must keep bounded range protecting both A and B'
    }
    Write-Host 'Worker Rule 22 multi-page 4082-response chain, retained prefixes, compressed E5 fork, empty-page E3/E4 replay, v3 gap-only re-upload and negative controls passed'

    # W5: Real Codex double-UUID rollout filenames (<ThreadUUID>_<PageUUID>) on W1 pages 2-6
    #     (pure new ledger + restart + Doctor quality.pagination + v3 gap-only clearance).
    $w5Dir=Seed-R21Case 'w5' $w1Hist
    $w5P5ZstName="rollout-$($pageStarts[4].ToString('yyyy-MM-ddTHH-mm-ss'))-${s1Id}_$($pageIds[4]).jsonl.zst"
    $w5P5PlainName="rollout-$($pageStarts[4].ToString('yyyy-MM-ddTHH-mm-ss'))-${s1Id}_$($pageIds[4]).jsonl"
    $w5P6Name="rollout-$($pageStarts[5].ToString('yyyy-MM-ddTHH-mm-ss'))-${s1Id}_$($pageIds[5]).jsonl"
    for ($pi=0;$pi -lt 5;$pi++) {
        $tsStr=$pageStarts[$pi].ToString('yyyy-MM-ddTHH-mm-ss')
        $srcZst=Join-Path "$w1Dir\home\archived_sessions" "rollout-$tsStr-$($pageIds[$pi]).jsonl.zst"
        $dstName=if ($pi -eq 0) { "rollout-$tsStr-$s1Id.jsonl.zst" } else { "rollout-$tsStr-${s1Id}_$($pageIds[$pi]).jsonl.zst" }
        Copy-Item -LiteralPath $srcZst -Destination (Join-Path "$w5Dir\home\archived_sessions" $dstName) -Force
    }
    Copy-Item -LiteralPath $p6Path -Destination (Join-Path "$w5Dir\home\sessions" $w5P6Name) -Force
    # Force an intermediate flush on first installation. A fresh batch must not
    # be mistaken for pre-upgrade staging and reprojected on the next launch.
    for ($i=0; $i -lt 48; $i++) {
        $f=Join-Path "$w5Dir\home\sessions" ("rollout-2026-12-15T13-00-00-"+[guid]::NewGuid()+".jsonl")
        [IO.File]::WriteAllText($f,'{"type":"thread_settings_applied","payload":{}}'+[Environment]::NewLine,$utf8NoBom)
        [IO.File]::SetLastWriteTimeUtc($f,[datetime]::UtcNow.AddMinutes(-2))
    }
    $w5Up=Run-R21Upload $w5Dir $acctKey $scanW1
    $w5Again=Run-R21Upload $w5Dir $acctKey $scanW1
    if (!$w5Up.ledgerRevision -or $w5Again.ledgerRevision -ne $w5Up.ledgerRevision) {
        throw "Fresh ledger was rewritten on restart: $($w5Up.ledgerRevision) -> $($w5Again.ledgerRevision)"
    }
    $w5Recv=(Wrap-R21V3 $w5Up.snapshot $scanW1).Peer
    if ((Sum-R21Tokens $w5Up.snapshot) -ne $expectedW1Total -or (Sum-R21Tokens $w5Recv) -ne $expectedW1Total -or
        $w5Recv.gapInfo.ContainsKey('openUntil') -or $w5Recv.gapInfo.ContainsKey('ranges') -or
        $w5Recv.gapInfo.slots.Count -ne 1 -or $w5Recv.partialDays.Count -ne 1 -or
        $w5Up.hash -cne $w5Again.hash -or
        $codec.Serialize($w5Up.snapshot.buckets) -cne $codec.Serialize($w1Up.snapshot.buckets)) {
        throw "W5 real double-UUID 6-page chain failed: sum=$(Sum-R21Tokens $w5Recv) partial=$($w5Recv.partialDays.Count) open=$($w5Recv.gapInfo.openUntil)"
    }
    if ($w5Up.snapshot.ContainsKey('pagination') -or !$w5Up.quality.ContainsKey('pagination') -or
        [long]$w5Up.quality.pagination.reconciled -ne 5 -or [long]$w5Up.quality.pagination.unrecognizedFiles -ne 0 -or
        [long]$w5Up.quality.pagination.bounded -ne 0 -or [long]$w5Up.quality.pagination.copyConflict -ne 0) {
        throw "W5 pagination diagnostics mismatch: $($codec.Serialize($w5Up.quality.pagination))"
    }
    $w5Db=(Get-ChildItem -LiteralPath $w5Dir -Filter 'machine-usage.*.v1.sqlite' | Select-Object -First 1).FullName
    $dbCheck5=[Activator]::CreateInstance($ledgerDbType,@($w5Db,$true))
    try {
        $st=$dbCheck5.Prepare('SELECT rules FROM meta')
        try { if (!$st.Step() -or $st.Int(0) -ne 24) { throw 'W5 expected rules=24' } } finally { $st.Dispose() }
        $st=$dbCheck5.Prepare('SELECT payload FROM events WHERE at=?').Bind((New-R21Bjt 12 15 13 14 24 957).UtcTicks)
        try {
            if (!$st.Step()) { throw 'W5 missing E1 opening event' }
            $entry=$ledgerEntryFn.Invoke($null,@(,[byte[]]$st.Blob(0)))
            if ($entry.HasBaseline -or $entry.Usage.Total -ne 136073) { throw 'W5 altered E1 opening response' }
        } finally { $st.Dispose() }
        $st=$dbCheck5.Prepare("SELECT count(*) FROM events WHERE reason='source' AND owner IS NULL")
        try { if (!$st.Step() -or $st.Int(0) -ne 1) { throw 'W5 expected 10-30 source compaction preserved' } } finally { $st.Dispose() }
        $st=$dbCheck5.Prepare("SELECT count(*) FROM events WHERE reason='turn' AND owner=?")
        [void]$st.Bind($acctKey)
        try { if (!$st.Step() -or $st.Int(0) -ne 1) { throw 'W5 expected 11-22 turn compaction preserved' } } finally { $st.Dispose() }
    } finally { $dbCheck5.Dispose() }

    # W6: Legacy Rule 22 DB with deleted P5_legacy.jsonl (verify=-1, extV3, PageId=null, LineEnds=null,
    #     FileId=PathId(P5_zst without .zst), 12192 lines, 1605 snapshots, 1 non-anchor entry lacking Response/ResponseAt)
    #     -> upgraded by real Rule 23 Worker -> reconciles E1 completely, preserves P5_legacy row & extV3 frame,
    #     triggers gap-only v3 re-upload (identical buckets, changed contentHash/scanBinding), unblocks calibration samples,
    #     and stays idempotent across Worker restart!
    $pathIdFn=$localType.GetMethod('PathId',$flags)
    $readFrameFn=$localType.GetMethod('ReadFrame',$flags)
    $ledgerBytesFn=$localType.GetMethod('LedgerBytes',$flags)
    $if=[Reflection.BindingFlags]'Public,NonPublic,Instance'
    function Set-LegacyP5ExtV3([string]$dir,[string]$plainPath,[int]$stripIdx,[bool]$stripRanges,[string]$tamperResp=$null) {
        $dbFile=(Get-ChildItem -LiteralPath $dir -Filter 'machine-usage.*.v1.sqlite' | Select-Object -First 1).FullName
        $plainId=[string]$pathIdFn.Invoke($null,[object[]]@([string]$plainPath))
        $db=[Activator]::CreateInstance($ledgerDbType,[object[]]@([string]$dbFile,$false))
        try {
            $st=$db.Prepare('SELECT frame FROM observations WHERE id=?').Bind([object[]]@([string]$plainId))
            try {
                if (!$st.Step()) { throw 'Missing P5 plain observation' }
                $log=$readFrameFn.Invoke($null,[object[]]@([string]$plainId,[byte[]]$st.Blob(0)))
            } finally { $st.Dispose() }
            $lt=$log.GetType()
            $lt.GetField('PageId',$if).SetValue($log,$null)
            $lt.GetField('LineEnds',$if).SetValue($log,$null)
            $lt.GetField('FrameExtVersion',$if).SetValue($log,[byte]3)
            $entries=$lt.GetField('Entries',$if).GetValue($log)
            if ($stripIdx -ge 0) {
                $e=$entries[$stripIdx]
                $e.GetType().GetField('Response',$if).SetValue($e,$null)
                $e.GetType().GetField('ResponseAt',$if).SetValue($e,0L)
            }
            if ($tamperResp) {
                $e=$entries[10]
                $dig=[Convert]::ToBase64String([Security.Cryptography.SHA256]::Create().ComputeHash($utf8NoBom.GetBytes($tamperResp)))
                $e.GetType().GetField('Response',$if).SetValue($e,$dig)
            }
            if ($stripRanges) {
                $lt.GetField('Ranges',$if).GetValue($log).Clear()
            }
            $v3=[byte[]]$ledgerBytesFn.Invoke($null,[object[]]@($log,$null,$null,$false))
            $db.Exec('BEGIN IMMEDIATE')
            $u1=$db.Prepare('UPDATE observations SET frame=? WHERE id=?'); try { $u1.Run([object[]]@($v3,[string]$plainId)) } finally { $u1.Dispose() }
            $u2=$db.Prepare('UPDATE sources SET verify=-1 WHERE id=?'); try { $u2.Run([object[]]@([string]$plainId)) } finally { $u2.Dispose() }
            $d1=$db.Prepare("DELETE FROM links WHERE id=? AND link LIKE 'p%'"); try { $d1.Run([object[]]@([string]$plainId)) } finally { $d1.Dispose() }
            $db.Exec('DELETE FROM tails; DELETE FROM page_aliases; DELETE FROM page_diag; UPDATE meta SET rules=22; PRAGMA user_version=0;')
            $db.Exec('COMMIT')
        } finally { $db.Dispose() }
    }

    foreach ($lMode in @('reconcile','no-ranges-bounded','tamper-conflict')) {
        $w6Case=if ($lMode -eq 'reconcile') { 'w6-ok' } elseif ($lMode -eq 'no-ranges-bounded') { 'w6-bnd' } else { 'w6-bad' }
        $w6Dir=Seed-R21Case $w6Case $w1Hist
        foreach ($folder in 'sessions','archived_sessions') {
            Get-ChildItem -LiteralPath "$w5Dir\home\$folder" -File | Copy-Item -Destination "$w6Dir\home\$folder" -Force
        }
        $w6PlainPath=Join-Path "$w6Dir\home\archived_sessions" $w5P5PlainName
        Copy-Item -LiteralPath $p5PlainPath -Destination $w6PlainPath -Force
        $null=Run-R21Upload $w6Dir $acctKey $scanW1
        $stripIdxArg = if ($lMode -eq 'reconcile') { 10 } else { -1 }
        $tamperArg = if ($lMode -eq 'tamper-conflict') { 'tampered-w6-resp' } else { $null }
        Set-LegacyP5ExtV3 $w6Dir $w6PlainPath $stripIdxArg ($lMode -eq 'no-ranges-bounded') $tamperArg
        Remove-Item -LiteralPath $w6PlainPath -Force
        $w6Up=Run-R21Upload $w6Dir $acctKey $scanW1
        $w6Recv=(Wrap-R21V3 $w6Up.snapshot $scanW1).Peer
        if ((Sum-R21Tokens $w6Up.snapshot) -ne $expectedW1Total -or (Sum-R21Tokens $w6Recv) -ne $expectedW1Total) {
            throw "W6 ($lMode) altered confirmed usage totals"
        }
        # Verify P5_legacy row was NEVER deleted and retains verify=-1 and original extV3 frame!
        $w6Db=(Get-ChildItem -LiteralPath $w6Dir -Filter 'machine-usage.*.v1.sqlite' | Select-Object -First 1).FullName
        $w6PlainId=[string]$pathIdFn.Invoke($null,[object[]]@([string]$w6PlainPath))
        $db6=[Activator]::CreateInstance($ledgerDbType,[object[]]@([string]$w6Db,$true))
        try {
            $st=$db6.Prepare('SELECT s.verify,o.frame FROM sources s JOIN observations o USING(id) WHERE s.id=?').Bind([object[]]@([string]$w6PlainId))
            try {
                if (!$st.Step() -or $st.Int(0) -ne -1) { throw "W6 ($lMode) lost P5_legacy source or verify=-1" }
                $lf=$readFrameFn.Invoke($null,[object[]]@([string]$w6PlainId,[byte[]]$st.Blob(1)))
                $lt=$lf.GetType()
                if ([byte]$lt.GetField('FrameExtVersion',$if).GetValue($lf) -ne 3 -or
                    $null -ne $lt.GetField('PageId',$if).GetValue($lf) -or
                    $null -ne $lt.GetField('LineEnds',$if).GetValue($lf)) {
                    throw "W6 ($lMode) mutated P5_legacy extV3 observation blob"
                }
            } finally { $st.Dispose() }
        } finally { $db6.Dispose() }

        if ($lMode -eq 'reconcile') {
            if ($w6Recv.gapInfo.ContainsKey('openUntil') -or $w6Recv.gapInfo.ContainsKey('ranges') -or
                $w6Recv.gapInfo.slots.Count -ne 1 -or $w6Recv.partialDays.Count -ne 1 -or
                $codec.Serialize($w6Up.snapshot.buckets) -cne $codec.Serialize($w5Up.snapshot.buckets)) {
                throw "W6 reconcile failed: open=$($w6Recv.gapInfo.openUntil) ranges=$($codec.Serialize($w6Recv.gapInfo.ranges)) partial=$($w6Recv.partialDays.Count)"
            }
            $w6Reup=Wrap-R21V3 $w6Up.snapshot $scanW1 $simOldWrap.Wire.contentHash
            if ($null -eq $w6Reup.Wire -or $w6Reup.Wire.contentHash -eq $simOldWrap.Wire.contentHash -or
                $w6Reup.Peer.scanBinding -eq $simOldWrap.Peer.scanBinding) {
                throw 'W6 gap-only clearance did not trigger v3 contentHash/scanBinding update'
            }
            if ((Test-R21IntervalBlocked $w6Reup.Peer (New-R21Bjt 12 15 13 0 0) (New-R21Bjt 12 15 13 14 59)) -or
                (Test-R21IntervalBlocked $w6Reup.Peer (New-R21Bjt 12 14 22 45 0) (New-R21Bjt 12 14 23 54 59))) {
                throw 'W6 cleared receiver still blocked calibration intervals'
            }
            $w6Restart=Run-R21Upload $w6Dir $acctKey $scanW1
            if ($w6Restart.hash -cne $w6Up.hash -or [long]$w6Restart.quality.pagination.reconciled -ne 5) {
                throw 'W6 worker restart was not idempotent'
            }
        } elseif ($lMode -eq 'no-ranges-bounded') {
            if ($w6Recv.gapInfo.ContainsKey('openUntil') -or !$w6Recv.gapInfo.ContainsKey('ranges') -or
                $w6Recv.gapInfo.ranges.Count -ne 1 -or [long]$w6Recv.gapInfo.ranges[0][0] -ne 1797310800 -or
                [long]$w6Recv.gapInfo.ranges[0][1] -ne 1797311400 -or [long]$w6Up.quality.pagination.bounded -ne 1) {
                throw "W6 no-ranges should stay bounded [1797310800,1797311400]: $($codec.Serialize($w6Recv.gapInfo))"
            }
        } else {
            if (!$w6Recv.gapInfo.ContainsKey('openUntil') -or [long]$w6Recv.gapInfo.openUntil -ne $e1Slot) {
                throw "W6 tampered P5_legacy failed to protect E1: $($codec.Serialize($w6Recv.gapInfo))"
            }
        }
    }

    # W7: Wrong thread prefix on double-UUID Page 5 stays hard open and reports unrecognizedFiles=1!
    $w7Dir=Seed-R21Case 'w7' $w1Hist
    $wrongThread='019a0500-0000-7000-8000-0000000000ff'
    foreach ($folder in 'sessions','archived_sessions') {
        Get-ChildItem -LiteralPath "$w5Dir\home\$folder" -File | Copy-Item -Destination "$w7Dir\home\$folder" -Force
    }
    $w7P5Old=Join-Path "$w7Dir\home\archived_sessions" $w5P5ZstName
    $w7P5Bad=Join-Path "$w7Dir\home\archived_sessions" ("rollout-$($pageStarts[4].ToString('yyyy-MM-ddTHH-mm-ss'))-${wrongThread}_$($pageIds[4]).jsonl.zst")
    Move-Item -LiteralPath $w7P5Old -Destination $w7P5Bad -Force
    $w7Up=Run-R21Upload $w7Dir $acctKey $scanW1
    $w7Recv=(Wrap-R21V3 $w7Up.snapshot $scanW1).Peer
    if (!$w7Recv.gapInfo.ContainsKey('openUntil') -or [long]$w7Recv.gapInfo.openUntil -ne $e1Slot -or
        [long]$w7Up.quality.pagination.unrecognizedFiles -ne 1) {
        throw "W7 wrong thread prefix failed to block reconciliation: open=$($w7Recv.gapInfo.openUntil) diag=$($codec.Serialize($w7Up.quality.pagination))"
    }
    Write-Host 'Worker Rule 23 real double-UUID 4082-response chain, legacy extV3 P5 alias/bounded/tamper, v3 gap-only clearance, restart idempotency and pagination diagnostics passed'
}
try {
    foreach ($i in 1..129) {
        $path=Join-Path $dir.FullName ("rollout-2026-12-20T15-00-00-"+[guid]::NewGuid()+".jsonl")
        [IO.File]::WriteAllText($path,'{"type":"thread_settings_applied","payload":{}}'+[Environment]::NewLine)
    }
    $index="$tmp\local-usage-index.local.v1.bin"
    $handle=[IO.File]::Open($path,'Open','ReadWrite','None')
    try {
        Invoke-WorkerScan scan $false
        if ((Test-Path $index) -or !(Test-Path "$index.resume")) { throw 'Incomplete build published or not checkpointed' }
        $prefix=[IO.File]::ReadAllBytes("$index.resume")
        Invoke-WorkerScan calibrate $false
    } finally { $handle.Dispose() }
    Invoke-WorkerScan scan $true
    $bytes=[IO.File]::ReadAllBytes($index)
    Invoke-WorkerScan ledger-scan $true
    Invoke-WorkerScan scan $true @{kind='scan';key=$null;ledger=$true}
    $shadow=Get-Content -LiteralPath "$tmp/ledger-shadow.json" -Raw | ConvertFrom-Json
    if ($shadow.Sources -ne 129 -or $shadow.Events -ne 0 -or
        (Get-ChildItem -LiteralPath $tmp -Filter 'machine-usage.*.sqlite').Length -le 0 -or
        [Convert]::ToBase64String($bytes) -ne [Convert]::ToBase64String([IO.File]::ReadAllBytes($index))) {
        throw 'Shadow scan changed the production index or failed to persist the ledger'
    }
    if ((Test-Path "$index.resume") -or $prefix.Length -lt 1000 -or $bytes.Length -le $prefix.Length -or
        [Convert]::ToBase64String($prefix) -ne [Convert]::ToBase64String($bytes,0,$prefix.Length)) {
        throw 'Expected resumed build to append the unlocked file'
    }
    Write-Host "Worker scan, incomplete calibration and resume passed ($($prefix.Length) -> $($bytes.Length) bytes)"
    # Two independent static caches share just the temporary calibration directory.
    $assembly=[IO.File]::ReadAllBytes($exe)
    $parent=[Reflection.Assembly]::Load($assembly).GetType('CodexNativeQuotaPatch')
    $parent.GetNestedType('UsageWorker','NonPublic').GetMethod('Enable').Invoke($null,$null)
    if (!$parent.GetNestedType('LocalUsage','NonPublic').GetProperty('UseLedger').GetValue($null,$null)) {
        throw 'The shipped helper must use the ledger without a trial file'
    }
    $sync=$parent.GetNestedType('UsageSync','NonPublic')
    $flags=[Reflection.BindingFlags]'Static,NonPublic'
    $panel=$sync.GetMethod('PlanHistory',$flags)
    # A rejected selection must not leave the picker and the worker using
    # different tiers. Allow history reads but prevent its atomic replacement.
    $savePlan=$sync.GetMethod('SaveReferencePlan',$flags)
    $planKey=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@('locked-plan'))
    $planHash=$planKey.Replace('+','-').Replace('/','_').TrimEnd('=')
    $planRoot=Join-Path $tmp 'locked-plan'
    $historyDir=New-Item -ItemType Directory -Path "$planRoot\account-calibration\$planHash" -Force
    $historyPath=Join-Path $historyDir 'plan-changes.json'
    [IO.File]::WriteAllText($historyPath,'[{"Plan":"pro100","At":0}]')
    $savePlan.Invoke($null,@([string]$planRoot,$planKey,'pro100',$null))
    $pickerPath="$planRoot\account-reference-plans\$planHash.txt"
    $originalHistory=[IO.File]::ReadAllText($historyPath)
    foreach ($locked in @($historyPath,$pickerPath)) {
        $historyLock=[IO.File]::Open($locked,'Open','Read','Read')
        try {
            $rejected=$false
            try { $savePlan.Invoke($null,@([string]$planRoot,$planKey,'pro200',$null)) }
            catch [System.Management.Automation.MethodInvocationException] {
                if ($_.Exception.GetBaseException() -isnot [IO.IOException]) { throw }
                $rejected=$true
            }
            if (!$rejected -or [IO.File]::ReadAllText($pickerPath) -ne 'pro100' -or [IO.File]::ReadAllText($historyPath) -cne $originalHistory) {
                throw "A failed selection changed the saved tier or its history while $locked was locked"
            }
        } finally { $historyLock.Dispose() }
    }
    $writer=[Reflection.Assembly]::Load($assembly).GetType('CodexNativeQuotaPatch').GetNestedType('UsageSync','NonPublic').GetMethod('PlanHistory',$flags)
    $now=[DateTimeOffset]::UtcNow
    $null=$panel.Invoke($null,@([string]$tmp,'plus',$now))
    $null=$writer.Invoke($null,@([string]$tmp,'plus',$now))
    $null=$writer.Invoke($null,@([string]$tmp,'pro200',$now.AddMinutes(1)))
    $planPath="$tmp\plan-changes.json"
    $saved=[IO.File]::ReadAllText($planPath)
    $null=$panel.Invoke($null,@([string]$tmp,'pro200',$now.AddMinutes(11)))
    if ([IO.File]::ReadAllText($planPath) -ne $saved) { throw 'Panel overwrote plan boundary' }

    Add-Type -AssemblyName System.Web.Extensions
    $codec=New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $source=$codec.DeserializeObject('{"selectedPlan":"pro200","apiModels":{"test":1}}')
    $from=$now.AddHours(-1)
    $reset=$now.AddDays(5).ToUnixTimeSeconds()
    $day=[int][Math]::Floor($now.LocalDateTime.Ticks/[TimeSpan]::TicksPerDay)
    $key=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@('fixture'))
    [IO.File]::WriteAllText("$tmp\home\auth.json",'{"tokens":{"account_id":"fixture","access_token":"fixture"}}')
    $windows=[Collections.Generic.List[object]]::new()
    $windows.Add($codec.DeserializeObject(('{"label":"Weekly","usedPercent":12,"resetAt":'+$reset+'}')))
    $quota=$codec.DeserializeObject('{}')
    $quota['windows']=$windows
    $record=$parent.GetNestedType('RecentUsage','NonPublic').GetMethod('Record')
    $null=$record.Invoke($null,@([string]$tmp,$key,'fixture',$quota,$from,$false,$null))
    $reply=Invoke-WorkerScan calibrate $true @{kind='calibrate';key=$key;source=$source;at=$now.UtcTicks}
    if ($reply.reference.apiModels.test -ne 1 -or $reply.reset -ne $reset -or !$reply.preview) {
        throw 'Missing calibration preview on the worker pipe'
    }
    $reply=Invoke-WorkerScan calibrate $true @{kind='calibrate';key=$key;source=$source;at=$now.UtcTicks;ledger=$true}
    if ($reply.reference.apiModels.test -ne 1 -or $reply.reset -ne $reset -or !$reply.preview) {
        throw 'Missing calibration preview on the ledger worker pipe'
    }
    # Add a dated forecast to exercise the typed JSON conversion and as-of lookup.
    $reply['preview']['Forecasts']=$codec.DeserializeObject((@{rows=@(@{Day=$day;Days=3;Start=($reset-604800);Reset=$reset;Model='test';Weekly=52.5})}|ConvertTo-Json -Depth 5)).rows
    $account=$key.Replace('+','-').Replace('/','_').TrimEnd('=')
    $config=@{version=1;accounts=@{$account=@{role='admin';enabled=$true;memberId='owner';groupId='test-group'}}}
    [IO.File]::WriteAllText("$tmp\sync-config.json",($config | ConvertTo-Json -Depth 5))
    $compute=$sync.GetField('Compute')
    $compute.SetValue($null,([scriptblock]{return $reply} -as $compute.FieldType))
    $sync.GetMethod('WorkerCalibration').Invoke($null,@([string]$tmp,$key,$source,$now))
    $offerFile="$tmp\account-calibration\$account\team-rates.json"
    $offer=[IO.File]::ReadAllText($offerFile) | ConvertFrom-Json
    if ($offer.group -ne 'test-group' -or $offer.days[-1].apiModels.test -ne 52.5) {
        throw 'Missing daily team reference after background calibration'
    }
    $changes=$panel.Invoke($null,@([string]$tmp,'pro200',$now.AddMinutes(12)))
    if ($changes[1].At -ne $now.AddMinutes(1).UtcTicks) { throw 'Stale plan cache after calibration' }
    $preview=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$source,$now.UtcTicks,$now.UtcTicks))
    if ($preview['apiModels']['test'] -ne 52.5) { throw 'Worker forecast unavailable before opening panel' }
    # The owner can select a different quote while a forecast is being prepared.
    $compute.SetValue($null,([scriptblock]{
        $config.accounts[$account].estimateModes=@{'2020-01-01'='modeldial'}
        [IO.File]::WriteAllText("$tmp\sync-config.json",($config | ConvertTo-Json -Depth 5))
        return $reply
    } -as $compute.FieldType))
    $sync.GetMethod('WorkerCalibration').Invoke($null,@([string]$tmp,$key,$source,$now))
    $offer=[IO.File]::ReadAllText($offerFile) | ConvertFrom-Json
    $preview=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$source,$now.UtcTicks,$now.UtcTicks))
    if ($offer.days[-1].estimateMode -ne 'modeldial' -or $offer.days[-1].apiModels.test -ne 1 -or $preview['apiModels']['test'] -ne 1) {
        throw 'Worker commit ignored the new owner selection'
    }
    $config.accounts[$account].Remove('estimateModes')
    [IO.File]::WriteAllText("$tmp\sync-config.json",($config | ConvertTo-Json -Depth 5))
    # Verify RunWorkerCalibration race guard rejects stale writes after Compute finishes.
    $staleSource=$codec.DeserializeObject('{"selectedPlan":"pro200","apiModels":{"test":99}}')
    $staleReply=$codec.DeserializeObject(($reply | ConvertTo-Json -Depth 8))
    $staleReply['reference']['apiModels']['test']=99
    $staleReply['preview']['Forecasts'][0]['Weekly']=99.9
    $compute.SetValue($null,([scriptblock]{return $staleReply} -as $compute.FieldType))
    $calls=0
    $runGuarded=$sync.GetMethod('RunWorkerCalibration',$flags)
    $guard=[Func[bool]]{ $script:calls++; return ($script:calls -le 2) }
    $offerBefore=[IO.File]::ReadAllText($offerFile)
    $accepted=$runGuarded.Invoke($null,@([string]$tmp,$key,$staleSource,$now,$guard))
    if ($accepted -or [IO.File]::ReadAllText($offerFile) -ne $offerBefore) { throw 'Stale worker calibration must not commit after account/plan switch' }
    $afterStale=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$source,$now.UtcTicks,$now.UtcTicks))
    if ($afterStale['basis'] -ne 'unverified') { throw 'Rejected worker calibration left stale preview active' }

    # Verify read-only PreloadActivePreview: account/plan/cycle/zone, old Pro legacy/Prior, invalidation and worker concurrency safety.
    $preload=$sync.GetMethod('PreloadActivePreview')
    $invalidate=$sync.GetMethod('InvalidateActivePreview',$flags)
    $zone=[TimeZoneInfo]::Local.Id
    $cycleStart=$reset-604800
    $planDir="$tmp\account-calibration\$account\pro200"
    New-Item -ItemType Directory -Path $planDir -Force | Out-Null
    $cycleFile="$planDir\weekly-$reset.json"
    $rollingFile="$planDir\rolling-v1.json"
    $legacyFile="$planDir\rolling-legacy-v1.json"
    $promotedCycle=@{
        evidenceVersion=2; start=$cycleStart; reset=$reset; suspect=@(); suspended=@(); evidence=@{}; trialHistory=@();
        reference=@{
            planName='pro'; selectedPlan='pro200'; referenceKind='current'; status='ok'; quoteDay=$day;
            apiModels=@{'gpt-6-astra'=1000};
            previousQuote=@{ planName='pro'; selectedPlan='pro200'; referenceKind='legacy20x'; status='snapshot'; apiModels=@{'gpt-6-astra'=700}; suspect=@() }
        }
    }
    [IO.File]::WriteAllText($cycleFile,($promotedCycle | ConvertTo-Json -Depth 8))
    $rollingBook=@{
        Zone=$zone; CycleStart=$cycleStart; CycleReset=$reset; QuoteDay=$day; QuoteOverrides=@{};
        Forecasts=@(@{ Day=$day; Days=3; Start=$cycleStart; Reset=$reset; Model='gpt-6-astra'; Weekly=1111 })
    }
    [IO.File]::WriteAllText($rollingFile,($rollingBook | ConvertTo-Json -Depth 8))
    $legacyBook=@{
        Zone=$zone; CycleStart=$cycleStart; CycleReset=$reset; QuoteDay=($day-1); QuoteOverrides=@{};
        Forecasts=@(@{ Day=($day-1); Days=3; Start=$cycleStart; Reset=$reset; Model='gpt-6-astra'; Weekly=777 })
    }
    [IO.File]::WriteAllText($legacyFile,($legacyBook | ConvertTo-Json -Depth 8))
    $diskBefore=(Get-ChildItem -LiteralPath $planDir | Sort-Object Name | ForEach-Object { "$($_.Name):$([IO.File]::ReadAllText($_.FullName))" }) -join '|'
    $ok=$preload.Invoke($null,@([string]$tmp,$key,'pro200',$now,$null,[Nullable[double]]$reset))
    $diskAfter=(Get-ChildItem -LiteralPath $planDir | Sort-Object Name | ForEach-Object { "$($_.Name):$([IO.File]::ReadAllText($_.FullName))" }) -join '|'
    if (!$ok -or $diskAfter -ne $diskBefore) { throw 'PreloadActivePreview failed or wrote to disk' }
    $liveSource=$codec.DeserializeObject('{"planName":"pro","selectedPlan":"pro200","referenceKind":"current","status":"ok","apiModels":{"gpt-6-astra":1000}}')
    $todayPreview=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$liveSource,$now.UtcTicks,$now.UtcTicks))
    $priorAt=$now.AddDays(-1)
    $priorPreview=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$liveSource,$priorAt.UtcTicks,$priorAt.UtcTicks))
    if ($todayPreview['apiModels']['gpt-6-astra'] -ne 1111 -or $priorPreview['apiModels']['gpt-6-astra'] -ne 777) {
        throw "Promoted Pro 200 preload mismatch: today=$($todayPreview['apiModels']['gpt-6-astra']) prior=$($priorPreview['apiModels']['gpt-6-astra'])"
    }
    $null=$preload.Invoke($null,@([string]$tmp,$key,'pro200',$now,$null,[Nullable[double]]($reset-3600)))
    $afterReset=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$liveSource,$now.UtcTicks,$now.UtcTicks))
    if ($afterReset['basis'] -ne 'unverified') { throw 'Changed weekly deadline retained stale preview' }
    # Timezone mismatch ignores rolling forecasts and falls back to cycle quote; invalidation clears preview.
    $invalidate.Invoke($null,$null)
    $cleared=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$liveSource,$now.UtcTicks,$now.UtcTicks))
    if ($cleared['basis'] -ne 'unverified') { throw 'InvalidateActivePreview did not clear preview' }
    $wrongZoneBook=@{
        Zone='Invalid/Zone'; CycleStart=$cycleStart; CycleReset=$reset; QuoteDay=$day; QuoteOverrides=@{};
        Forecasts=@(@{ Day=$day; Days=3; Start=$cycleStart; Reset=$reset; Model='gpt-6-astra'; Weekly=9999 })
    }
    [IO.File]::WriteAllText($rollingFile,($wrongZoneBook | ConvertTo-Json -Depth 8))
    [IO.File]::WriteAllText($legacyFile,($wrongZoneBook | ConvertTo-Json -Depth 8))
    if (!$preload.Invoke($null,@([string]$tmp,$key,'pro200',$now,$null,[Nullable[double]]$reset))) { throw 'Preload should still load cycle quote on zone mismatch' }
    $zoneFallback=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$liveSource,$now.UtcTicks,$now.UtcTicks))
    $priorZoneFallback=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$liveSource,$priorAt.UtcTicks,$priorAt.UtcTicks))
    if ($zoneFallback['apiModels']['gpt-6-astra'] -ne 1000 -or $priorZoneFallback['apiModels']['gpt-6-astra'] -ne 700) {
        throw 'Timezone mismatch leaked stale rolling or legacy Prior forecasts'
    }
    # Pure old Pro 20x (non-provisional) loads rolling-legacy-v1.json; wrong plan in file is rejected.
    $invalidate.Invoke($null,$null)
    [IO.File]::WriteAllText($legacyFile,($legacyBook | ConvertTo-Json -Depth 8))
    $pureLegacy=@{
        evidenceVersion=2; start=$cycleStart; reset=$reset; suspect=@(); suspended=@(); evidence=@{}; trialHistory=@();
        reference=@{ planName='pro'; selectedPlan='pro200'; referenceKind='legacy20x'; status='snapshot'; apiModels=@{'gpt-6-astra'=700} }
    }
    [IO.File]::WriteAllText($cycleFile,($pureLegacy | ConvertTo-Json -Depth 8))
    if (!$preload.Invoke($null,@([string]$tmp,$key,'pro200',$now,$null,[Nullable[double]]$reset))) { throw 'Pure legacy Pro 200 preload failed' }
    $legacySource=$codec.DeserializeObject('{"planName":"pro","selectedPlan":"pro200","referenceKind":"legacy20x","status":"snapshot","apiModels":{"gpt-6-astra":700}}')
    $legacyPreview=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$legacySource,$now.UtcTicks,$now.UtcTicks))
    if ($legacyPreview['apiModels']['gpt-6-astra'] -ne 777) { throw 'Pure legacy Pro 200 did not load rolling-legacy-v1.json' }
    # Concurrent Worker update wins over an in-flight preload.
    $invalidate.Invoke($null,$null)
    $compute.SetValue($null,([scriptblock]{return $reply} -as $compute.FieldType))
    $raceStep=0
    $raceGuard=[Func[bool]]{
        $script:raceStep++
        if ($script:raceStep -eq 2) { $sync.GetMethod('WorkerCalibration').Invoke($null,@([string]$tmp,$key,$source,$now)) }
        return $true
    }
    $preloadWon=$preload.Invoke($null,@([string]$tmp,$key,'pro200',$now,$raceGuard,[Nullable[double]]$reset))
    if ($preloadWon) { throw 'In-flight preload must not overwrite concurrent Worker update' }
    $winner=$sync.GetMethod('PreviewReference').Invoke($null,@([string]$tmp,$key,$source,$now.UtcTicks,$now.UtcTicks))
    if ($winner['apiModels']['test'] -ne 52.5) { throw 'Concurrent Worker preview was overwritten by preload' }
    # Wrong selectedPlan inside saved cycle file is rejected.
    $invalidate.Invoke($null,$null)
    $mismatchedPlan=@{ evidenceVersion=2; start=$cycleStart; reset=$reset; reference=@{ selectedPlan='pro100'; apiModels=@{'gpt-6-astra'=500} } }
    [IO.File]::WriteAllText($cycleFile,($mismatchedPlan | ConvertTo-Json -Depth 8))
    if ($preload.Invoke($null,@([string]$tmp,$key,'pro200',$now,$null,[Nullable[double]]$reset))) { throw 'Preload accepted mismatched plan inside cycle file' }

    # Verify workerRevision advances only on real visible calibration changes, not identical repeats.
    $invalidate.Invoke($null,$null)
    $compute.SetValue($null,([scriptblock]{return $reply} -as $compute.FieldType))
    $revProp=$sync.GetProperty('CalibrationRevision')
    $null=$sync.GetMethod('WorkerCalibration').Invoke($null,@([string]$tmp,$key,$source,$now))
    $rev1=$revProp.GetValue($null,$null)
    $sameReply=$codec.DeserializeObject(($reply | ConvertTo-Json -Depth 8))
    $sameReply['reference']['lastAttemptAt']=$now.AddMinutes(5).ToString('o')
    $compute.SetValue($null,([scriptblock]{return $sameReply} -as $compute.FieldType))
    $null=$sync.GetMethod('WorkerCalibration').Invoke($null,@([string]$tmp,$key,$source,$now.AddMinutes(5)))
    $rev2=$revProp.GetValue($null,$null)
    if ($rev2 -ne $rev1) { throw "Identical worker calibration must not advance CalibrationRevision ($rev1 -> $rev2)" }
    $nextDayReply=$codec.DeserializeObject(($reply | ConvertTo-Json -Depth 8))
    $nextDayReply['preview']['Forecasts']=$codec.DeserializeObject((@{rows=@(@{Day=$day;Days=3;Start=($reset-604800);Reset=$reset;Model='test';Weekly=52.5},@{Day=($day+1);Days=3;Start=($reset-604800);Reset=$reset;Model='test';Weekly=52.5})}|ConvertTo-Json -Depth 5)).rows
    $compute.SetValue($null,([scriptblock]{return $nextDayReply} -as $compute.FieldType))
    $null=$sync.GetMethod('WorkerCalibration').Invoke($null,@([string]$tmp,$key,$source,$now.AddDays(1)))
    $rev3=$revProp.GetValue($null,$null)
    if ($rev3 -le $rev2) { throw 'New same-cycle day forecast must advance CalibrationRevision' }

    # Verify NeedsPreviewQuote detects Pro 200 legacy20x needing promotion to current while preserving locked current quotes.
    $needsQuote=$sync.GetMethod('NeedsPreviewQuote',$flags)
    $invalidate.Invoke($null,$null)
    [IO.File]::WriteAllText($cycleFile,($pureLegacy | ConvertTo-Json -Depth 8))
    [IO.File]::WriteAllText($legacyFile,($legacyBook | ConvertTo-Json -Depth 8))
    if (!$preload.Invoke($null,@([string]$tmp,$key,'pro200',$now,$null,[Nullable[double]]$reset))) { throw 'Legacy Pro 200 preload failed before NeedsPreviewQuote check' }
    if ($needsQuote.Invoke($null,@([string]$tmp,$key,$legacySource))) { throw 'Legacy source must not request promotion from legacy20x' }
    if (!$needsQuote.Invoke($null,@([string]$tmp,$key,$liveSource))) { throw 'NeedsPreviewQuote must detect Pro 200 legacy20x upgrade to current' }
    $invalidate.Invoke($null,$null)
    [IO.File]::WriteAllText($cycleFile,($promotedCycle | ConvertTo-Json -Depth 8))
    [IO.File]::WriteAllText($rollingFile,($rollingBook | ConvertTo-Json -Depth 8))
    if (!$preload.Invoke($null,@([string]$tmp,$key,'pro200',$now,$null,[Nullable[double]]$reset))) { throw 'Promoted Pro 200 preload failed before NeedsPreviewQuote lock check' }
    if ($needsQuote.Invoke($null,@([string]$tmp,$key,$liveSource))) { throw 'Already-promoted current Pro 200 must preserve first valid locked quote' }

    # Verify real --usage-worker subprocess defers disk writes until parent validates active account/Pro tier.
    $realTmp=Join-Path ([IO.Path]::GetTempPath()) ('card-worker-real-'+[guid]::NewGuid())
    try {
        $null=New-Item -ItemType Directory -Path "$realTmp\home\sessions" -Force
        $realExe=(Copy-Item "$PSScriptRoot\..\skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe" $realTmp -PassThru).FullName
        $realAcct=$parent.GetMethod('AccountFingerprint',$flags).Invoke($null,@('real-worker-acct'))
        $realHash=$realAcct.Replace('+','-').Replace('/','_').TrimEnd('=')
        [IO.File]::WriteAllText("$realTmp\home\auth.json",'{"tokens":{"account_id":"real-worker-acct","access_token":"fixture"}}')
        $null=New-Item -ItemType Directory -Path "$realTmp\account-calibration\$realHash\plus" -Force
        $null=$record.Invoke($null,@([string]$realTmp,$realAcct,'real-worker-acct',$quota,$from,$false,$null))
        $realSource=$codec.DeserializeObject('{"planName":"pro","selectedPlan":"pro200","referenceKind":"current","status":"ok","apiModels":{"gpt-6-astra":1000}}')
        $saveRefPlan=$sync.GetMethod('SaveReferencePlan',$flags)
        $refPlansType=$parent.GetNestedType('ReferencePlans','NonPublic')
        $readRefPlan=$refPlansType.GetMethod('Read')
        $saveRefPlan.Invoke($null,@([string]$realTmp,$realAcct,'pro200',[Func[bool]]{return $true}))
        $realHistoryPath="$realTmp\account-calibration\$realHash\plan-changes.json"
        $script:switchedHistory=$null
        $realChildCompute=[scriptblock]{
            param($r,$l,$req,$prev)
            $beforeHistory=[IO.File]::ReadAllText($realHistoryPath)
            $psi=[Diagnostics.ProcessStartInfo]::new($realExe,'--usage-worker')
            $psi.UseShellExecute=$false
            $psi.CreateNoWindow=$true
            $psi.RedirectStandardInput=$true
            $psi.RedirectStandardOutput=$true
            $psi.EnvironmentVariables['CODEX_HOME']="$realTmp\home"
            $proc=[Diagnostics.Process]::Start($psi)
            try {
                $req['ledger']=$true
                $proc.StandardInput.WriteLine(($req | ConvertTo-Json -Depth 10 -Compress))
                $proc.StandardInput.WriteLine('-')
                $proc.StandardInput.WriteLine('-')
                $proc.StandardInput.Close()
                $out=$proc.StandardOutput.ReadToEndAsync()
                if (!$proc.WaitForExit(15000)) { $proc.Kill(); throw 'real worker timeout' }
                $lines=$out.Result -split '\r?\n'
                if ($proc.ExitCode -ne 0) { throw "real worker exited with $($proc.ExitCode)" }
                $parsed=$codec.DeserializeObject($lines[0])
                if ([IO.File]::ReadAllText($realHistoryPath) -cne $beforeHistory -or
                    (Test-Path "$realTmp\account-calibration\$realHash\pro200") -or
                    (Test-Path "$realTmp\account-calibration\$realHash\pro100")) {
                    throw 'Real worker child wrote calibration files to disk before parent validation'
                }
                if (-not $script:switchedHistory) {
                    $null=$saveRefPlan.Invoke($null,@([string]$realTmp,$realAcct,'pro100',[Func[bool]]{return $true}))
                    $script:switchedHistory=[IO.File]::ReadAllText($realHistoryPath)
                }
                return $parsed
            } finally { $proc.Dispose() }
        }
        $compute.SetValue($null,($realChildCompute -as $compute.FieldType))
        $tierGuard=[Func[bool]]{ return ($readRefPlan.Invoke($null,@([string]$realTmp,$realAcct)) -eq 'pro200') }
        $staleOk=$runGuarded.Invoke($null,@([string]$realTmp,$realAcct,$realSource,[DateTimeOffset]::UtcNow,$tierGuard))
        if ($staleOk) { throw 'Real worker calibration must be rejected after mid-flight Pro tier switch' }
        if ([IO.File]::ReadAllText($realHistoryPath) -cne $script:switchedHistory -or
            (($script:switchedHistory | ConvertFrom-Json).Plan -join ',') -ne 'plus,pro200,pro100' -or
            (Test-Path "$realTmp\account-calibration\$realHash\pro200")) {
            throw 'Stale real worker committed plan-changes.json or pro200 weekly files after Pro tier switch'
        }
        # Now allow active commit for pro100 and verify real disk writes succeed.
        $owner=@{role='admin';enabled=$true;memberId='owner';groupId='real-test-group';estimateModes=@{'2020-01-01'='modeldial'}}
        [IO.File]::WriteAllText("$realTmp\sync-config.json",(@{version=1;accounts=@{$realHash=$owner}} | ConvertTo-Json -Depth 5))
        $null=New-Item -ItemType Directory -Path "$realTmp\sync-cache" -Force
        [IO.File]::WriteAllText("$realTmp\sync-cache\$realHash.json",(@{groupId=$owner.groupId;memberId=$owner.memberId;lastSyncAt=[DateTimeOffset]::UtcNow.ToString('o')} | ConvertTo-Json))
        $pro100Source=$codec.DeserializeObject('{"planName":"pro","selectedPlan":"pro100","referenceKind":"current","status":"ok","apiModels":{"gpt-6-astra":500}}')
        $pro100Guard=[Func[bool]]{ return ($readRefPlan.Invoke($null,@([string]$realTmp,$realAcct)) -eq 'pro100') }
        $freshOk=$runGuarded.Invoke($null,@([string]$realTmp,$realAcct,$pro100Source,[DateTimeOffset]::UtcNow,$pro100Guard))
        if (-not $freshOk) { throw 'Active real worker calibration for pro100 should commit' }
        if (!(Test-Path "$realTmp\account-calibration\$realHash\plan-changes.json") -or
            !(Test-Path "$realTmp\account-calibration\$realHash\pro100\weekly-$reset.json")) {
            throw 'Active real worker did not commit plan-changes.json and weekly file to disk'
        }
        $teamRates=[IO.File]::ReadAllText("$realTmp\account-calibration\$realHash\team-rates.json") | ConvertFrom-Json
        if ($teamRates.plan -ne 'pro100' -or $teamRates.days[-1].estimateMode -ne 'modeldial' -or
            $teamRates.days[-1].basis -ne 'cycle' -or $teamRates.days[-1].apiModels.'gpt-6-astra' -ne 500) {
            throw 'Packaged worker did not publish the selected ModelDial quote with the new tier'
        }
    } finally {
        if ((Test-Path -LiteralPath $realTmp) -and (Split-Path $realTmp -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
            (Split-Path $realTmp -Leaf) -like 'card-worker-real-*') { Remove-Item -LiteralPath $realTmp -Recurse -Force }
    }
    Write-Host 'Plan persistence, refresh, preload validation, real deferred writes, revision and preview passed'

    Test-WorkerGapRecovery (Join-Path $tmp 'gap')
    Test-WorkerInitialBalanceCalibration (Join-Path $tmp 'init-cal') $Rule16Helper
    Test-WorkerForkInheritanceAndRecovery (Join-Path $tmp 'fork-rec')
    Test-WorkerPaginatedSegmentReconciliation (Join-Path $tmp 'r19-paginated')
    Test-WorkerRule21MultiPageAndForkRegressions (Join-Path $tmp 'r21-paginated')
} finally {
    if ((Resolve-Path -LiteralPath $tmp).Path -eq $tmp -and (Split-Path $tmp -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        (Split-Path $tmp -Leaf) -like 'card-worker-*') { Remove-Item -LiteralPath $tmp -Recurse -Force }
}
