# Exercise the shipped process and its real stdin/stdout protocol with no user data.
param([string]$PreviousHelper, [string]$Rule15Helper)
$ErrorActionPreference='Stop'
$tmp=Join-Path ([IO.Path]::GetTempPath()) ('card-worker-'+[guid]::NewGuid())
$dir=New-Item -ItemType Directory -Path "$tmp\home\sessions" -Force
$exe=(Copy-Item "$PSScriptRoot\..\skills\codex-usage-card\assets\native-patch\CodexNativeQuotaPatch.next.exe" $tmp -PassThru).FullName
function Invoke-WorkerScan([string]$kind,[bool]$expected,$request=$null) {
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
        $p.StandardInput.WriteLine('-')
        $p.StandardInput.WriteLine('-')
        $p.StandardInput.Close()
        $reader=$p.StandardOutput.ReadToEndAsync()
        if (!$p.WaitForExit(15000)) { $p.Kill(); throw 'worker timeout' }
        $lines=$reader.Result -split '\r?\n'
        $result=$lines[0] | ConvertFrom-Json
        $upload=$kind -eq 'upload'
        $success=if ($upload) { $result.ok } else { $result.complete }
        $proof=if (!$upload) { '^-$' } elseif ($result.snapshot.buckets.Count -eq 0) { '^\+$' } else { '^\+.+$' }
        if ($p.ExitCode -ne 0 -or $lines[1] -notmatch $proof -or $lines[2] -notmatch $proof -or
            $success -ne $expected) { throw "$kind reply invalid: $lines" }
        if ($kind -ne 'ledger-scan' -and $result.ledger -ne [bool]$request.ledger) { throw 'Worker used wrong backend' }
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
                    ($peer.gapSlots -join ',') -ne ($slots -join ',')) {
                    throw "Long prefix pass $pass (duplicate=$repeat) got $($peer.partialDays.Count) dates, $($peer.gapSlots.Count) slots and $sum tokens."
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
} finally {
    if ((Resolve-Path -LiteralPath $tmp).Path -eq $tmp -and (Split-Path $tmp -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        (Split-Path $tmp -Leaf) -like 'card-worker-*') { Remove-Item -LiteralPath $tmp -Recurse -Force }
}
