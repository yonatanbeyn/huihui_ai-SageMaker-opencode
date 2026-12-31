#!/usr/bin/env bash
# Deploy a huihui-ai abliterated 27B model to a SageMaker real-time endpoint.
# Run ./huihui.sh help for commands.
set -euo pipefail
export AWS_PAGER=""
HERE="$(cd "$(dirname "$0")" && pwd)"

# ---- settings (override with environment variables) ----
REGION="${REGION:-us-east-1}"
MODEL_ID="${MODEL_ID:-huihui-ai/Huihui-Qwen3.8-27B-abliterated}"
REVISION="${REVISION:-739e3c5b89849f6c238ce1e5b70008612ae42cdd}"
NAME="${NAME:-huihui-qwen38-27b}"
# Tried in order, because AWS often runs out of one type. Both have one 48 GB L40S.
# About $2.80/hour and $2.61/hour.
INSTANCE="${INSTANCE:-ml.g6e.2xlarge ml.g6e.xlarge}"
MAX_MODEL_LEN="${MAX_MODEL_LEN:-65536}"       # prompt + reply tokens; keep opencode.json in step
MAX_REQUESTS_AT_ONCE="${MAX_REQUESTS_AT_ONCE:-8}" # vLLM's default of 256 doesn't fit in memory with this model
QUANTIZATION="${QUANTIZATION:-fp8_per_tensor}" # applied while loading
COPY_INSTANCE="${COPY_INSTANCE:-ml.m5.xlarge}"

# vLLM 0.34 / CUDA 13. It needs the 580 driver, hence the explicit host AMI.
IMAGE="${IMAGE:-763104351884.dkr.ecr.$REGION.amazonaws.com/huggingface-vllm:0.34.0-transformers5.19.0-gpu-py312-cu130-ubuntu24.04-v1.0}"
HOST_AMI="al2023-ami-sagemaker-inference-gpu-4-1"
COPY_IMAGE="${COPY_IMAGE:-683313688378.dkr.ecr.us-east-1.amazonaws.com/sagemaker-scikit-learn:1.2-1-cpu-py3}"

export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"

say() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

init() {
  command -v aws >/dev/null || die "the aws CLI is not installed"
  command -v jq >/dev/null || die "jq is not installed"
  ACCOUNT="$(aws sts get-caller-identity --query Account --output text)" || die "AWS credentials are not working"
  BUCKET="${BUCKET:-huihui-models-$ACCOUNT-$REGION}"
  ROLE_NAME="${ROLE_NAME:-$NAME-sagemaker}"
  ROLE_ARN="arn:aws:iam::$ACCOUNT:role/$ROLE_NAME"
  PREFIX="models/$MODEL_ID/$REVISION/"
  MARKER="markers/$MODEL_ID/$REVISION.json"
  # SageMaker models and configs can't be edited, so their name includes a hash
  # of the settings. Changed settings produce a new name.
  local hash
  hash="$(printf '%s|' "$BUCKET" "$PREFIX" "$IMAGE" "$INSTANCE" "$MAX_MODEL_LEN" "$MAX_REQUESTS_AT_ONCE" "$QUANTIZATION" "$HOST_AMI" "$ROLE_ARN" | shasum | cut -c1-8)"
  RESOURCE="$NAME-$hash"
}

# Prints the endpoint status, or "None" if it doesn't exist. Other errors stop the script.
endpoint_status() {
  local out
  if out="$(aws sagemaker describe-endpoint --endpoint-name "$NAME" --query EndpointStatus --output text 2>&1)"; then
    echo "$out"
  elif [[ "$out" == *"Could not find"* ]]; then
    echo None
  else
    die "$out"
  fi
}

ensure_bucket() {
  local out
  if out="$(aws s3api head-bucket --bucket "$BUCKET" --expected-bucket-owner "$ACCOUNT" 2>&1)"; then return; fi
  [[ "$out" == *404* ]] || die "can't use bucket $BUCKET: $out"
  say "creating private bucket $BUCKET"
  if [ "$REGION" = us-east-1 ]; then
    aws s3api create-bucket --bucket "$BUCKET" >/dev/null
  else
    aws s3api create-bucket --bucket "$BUCKET" --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null
  fi
  aws s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
}

ensure_role() {
  local out
  if ! out="$(aws iam get-role --role-name "$ROLE_NAME" 2>&1)"; then
    [[ "$out" == *NoSuchEntity* ]] || die "$out"
    say "creating IAM role $ROLE_NAME"
    aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document \
      '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"sagemaker.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  fi
  aws iam put-role-policy --role-name "$ROLE_NAME" --policy-name access --policy-document "$(jq -n --arg b "$BUCKET" '{
    Version:"2012-10-17", Statement:[
      {Effect:"Allow",Action:["s3:ListBucket","s3:GetBucketLocation"],Resource:"arn:aws:s3:::\($b)"},
      {Effect:"Allow",Action:["s3:GetObject","s3:PutObject","s3:AbortMultipartUpload"],Resource:"arn:aws:s3:::\($b)/*"},
      {Effect:"Allow",Action:["ecr:GetAuthorizationToken","ecr:BatchGetImage","ecr:GetDownloadUrlForLayer","ecr:BatchCheckLayerAvailability"],Resource:"*"},
      {Effect:"Allow",Action:["logs:CreateLogGroup","logs:CreateLogStream","logs:PutLogEvents","logs:DescribeLogStreams","cloudwatch:PutMetricData"],Resource:"*"}
    ]}')"
}

# A new IAM role takes a few seconds to become usable, so retry only that error.
retry_role() {
  local out i
  for i in 1 2 3 4 5 6 7 8; do
    if out="$("$@" 2>&1)"; then return 0; fi
    case "$out" in
      *"assume"*|*"Could not access model data"*) say "waiting for the IAM role to become usable"; sleep 10 ;;
      *) die "$out" ;;
    esac
  done
  die "$out"
}

model_in_s3() {
  local out
  if out="$(aws s3api head-object --bucket "$BUCKET" --key "$MARKER" 2>&1)"; then return 0; fi
  [[ "$out" == *404* ]] || die "$out"
  return 1
}

ensure_model_in_s3() {
  if model_in_s3; then say "model is already in s3://$BUCKET/$PREFIX"; return; fi

  local job status
  job="$(aws sagemaker list-processing-jobs --name-contains "$NAME-copy" --status-equals InProgress \
    --query 'ProcessingJobSummaries[0].ProcessingJobName' --output text)"
  if [ "$job" = None ]; then
    job="$NAME-copy-$(date +%Y%m%d-%H%M%S)"
    say "copying $MODEL_ID to S3 inside AWS (about 55 GB), job $job"
    aws s3 cp --only-show-errors "$HERE/copy_to_s3.py" "s3://$BUCKET/code/copy_to_s3.py"
    retry_role aws sagemaker create-processing-job --cli-input-json "$(jq -n \
      --arg job "$job" --arg role "$ROLE_ARN" --arg image "$COPY_IMAGE" --arg inst "$COPY_INSTANCE" \
      --arg code "s3://$BUCKET/code/copy_to_s3.py" --arg repo "$MODEL_ID" --arg rev "$REVISION" \
      --arg bucket "$BUCKET" --arg prefix "$PREFIX" --arg marker "$MARKER" '{
        ProcessingJobName:$job, RoleArn:$role,
        AppSpecification:{ImageUri:$image,
          ContainerEntrypoint:["python3","/opt/ml/processing/code/copy_to_s3.py"],
          ContainerArguments:[$repo,$rev,$bucket,$prefix,$marker]},
        ProcessingInputs:[{InputName:"code",S3Input:{S3Uri:$code,LocalPath:"/opt/ml/processing/code",
          S3DataType:"S3Prefix",S3InputMode:"File"}}],
        ProcessingResources:{ClusterConfig:{InstanceCount:1,InstanceType:$inst,VolumeSizeInGB:30}},
        StoppingCondition:{MaxRuntimeInSeconds:14400}}')"
  else
    say "a copy job is already running: $job"
  fi

  while :; do
    status="$(aws sagemaker describe-processing-job --processing-job-name "$job" --query ProcessingJobStatus --output text)"
    case "$status" in
      Completed) break ;;
      Failed|Stopped)
        aws sagemaker describe-processing-job --processing-job-name "$job" --query '[FailureReason,ExitMessage]' --output text >&2
        die "copy job $status. See: aws logs tail /aws/sagemaker/ProcessingJobs --log-stream-name-prefix $job --since 5h --region $REGION. Rerunning resumes the copy." ;;
    esac
    say "copy: $status, $(aws s3 ls "s3://$BUCKET/$PREFIX" --recursive --summarize --human-readable 2>/dev/null | awk '/Total Size/{print $3,$4}') in S3"
    sleep 30
  done
  model_in_s3 || die "the copy job finished but this model's completion marker is missing. Rerun ./huihui.sh up"
  say "copy complete"
}

ensure_model() {
  local out
  if out="$(aws sagemaker describe-model --model-name "$RESOURCE" 2>&1)"; then say "SageMaker model $RESOURCE is registered"; return; fi
  [[ "$out" == *"Could not find"* ]] || die "$out"
  say "registering SageMaker model $RESOURCE"
  # The container turns SM_VLLM_X into the vLLM flag --x. An empty value is a bare flag.
  retry_role aws sagemaker create-model --cli-input-json "$(jq -n \
    --arg name "$RESOURCE" --arg role "$ROLE_ARN" --arg image "$IMAGE" --arg s3 "s3://$BUCKET/$PREFIX" \
    --arg len "$MAX_MODEL_LEN" --arg seqs "$MAX_REQUESTS_AT_ONCE" --arg quant "$QUANTIZATION" --arg served "$NAME" '{
      ModelName:$name, ExecutionRoleArn:$role,
      PrimaryContainer:{Image:$image,
        ModelDataSource:{S3DataSource:{S3Uri:$s3,S3DataType:"S3Prefix",CompressionType:"None"}},
        Environment:({
          SM_VLLM_MODEL:"/opt/ml/model",
          SM_VLLM_SERVED_MODEL_NAME:$served,
          SM_VLLM_MAX_MODEL_LEN:$len,
          SM_VLLM_MAX_NUM_SEQS:$seqs,
          SM_VLLM_GPU_MEMORY_UTILIZATION:"0.90",
          SM_VLLM_REASONING_PARSER:"qwen3",
          SM_VLLM_ENABLE_AUTO_TOOL_CHOICE:"",
          SM_VLLM_TOOL_CALL_PARSER:"qwen3_coder"
        } + (if $quant == "none" then {} else {
          SM_VLLM_QUANTIZATION:$quant,
          SM_VLLM_QUANTIZATION_CONFIG:({ignore:["re:.*visual.*"]}|tojson)
        } end))}}')"
}

ensure_endpoint_config() {
  local out
  if out="$(aws sagemaker describe-endpoint-config --endpoint-config-name "$RESOURCE" 2>&1)"; then return; fi
  [[ "$out" == *"Could not find"* ]] || die "$out"
  aws sagemaker create-endpoint-config --endpoint-config-name "$RESOURCE" --production-variants "$(jq -n \
    --arg model "$RESOURCE" --arg inst "$INSTANCE" --arg ami "$HOST_AMI" '[{
      VariantName:"main", ModelName:$model, InitialInstanceCount:1,
      InstancePools:($inst | split(" ") | to_entries | map({InstanceType:.value, Priority:(.key+1)})),
      VariantInstanceProvisionTimeoutInSeconds:900,
      InferenceAmiVersion:$ami,
      ModelDataDownloadTimeoutInSeconds:3600, ContainerStartupHealthCheckTimeoutInSeconds:1200}]')" >/dev/null
}

ensure_endpoint() {
  local status current crash since="$(date +%s)000" old_logs="[]"
  status="$(endpoint_status)"
  if [ "$status" = Failed ]; then
    say "removing the failed endpoint before retrying"
    aws sagemaker delete-endpoint --endpoint-name "$NAME"
    status=Deleting
  fi
  while [ "$status" = Deleting ]; do sleep 10; status="$(endpoint_status)"; done

  if [ "$status" = None ]; then
    say "creating endpoint $NAME on the first available of: $INSTANCE. It bills until you run: ./huihui.sh destroy"
    # A deleted endpoint's server can keep logging for a while, so remember its log streams.
    old_logs="$(aws logs describe-log-streams --log-group-name "/aws/sagemaker/Endpoints/$NAME" \
      --query 'logStreams[].logStreamName' --output json 2>/dev/null | jq -cs 'add // []' || echo '[]')"
    aws sagemaker create-endpoint --endpoint-name "$NAME" --endpoint-config-name "$RESOURCE" >/dev/null
  else
    current="$(aws sagemaker describe-endpoint --endpoint-name "$NAME" --query EndpointConfigName --output text)"
    [ "$current" = "$RESOURCE" ] || die "endpoint $NAME is running with different settings ($current). Run ./huihui.sh destroy, then up."
  fi

  trap 'say "stopped waiting, but the endpoint still exists and bills. Remove it with: ./huihui.sh destroy"; exit 130' INT
  while :; do
    status="$(endpoint_status)"
    case "$status" in
      InService) break ;;
      Failed)
        aws sagemaker describe-endpoint --endpoint-name "$NAME" --query FailureReason --output text >&2
        die "the endpoint failed to start. Check ./huihui.sh logs, then run ./huihui.sh destroy" ;;
      None|Deleting) die "the endpoint was deleted while starting" ;;
    esac
    # SageMaker keeps saying "Creating" while a crashing server restarts, so check its log.
    crash="$(aws logs filter-log-events --log-group-name "/aws/sagemaker/Endpoints/$NAME" --start-time "$since" \
      --filter-pattern '"EngineCore" "Error:"' --query 'events[].[logStreamName,message]' --output json 2>/dev/null \
      | jq -rs --argjson old "$old_logs" 'add // [] | map(select(.[0] as $s | $old | index($s) | not)) | last | .[1] // empty' || true)"
    if [ -n "$crash" ]; then
      printf '%s\n' "$crash" >&2
      die "the model server is crashing on startup and still bills. Run ./huihui.sh destroy, fix the setting, then up."
    fi
    say "endpoint: $status"
    sleep 30
  done
  trap - INT
  say "endpoint $NAME is ready. Try: ./huihui.sh chat \"hello\""
}

cmd_up() {
  ensure_bucket
  ensure_role
  ensure_model_in_s3
  ensure_model
  ensure_endpoint_config
  ensure_endpoint
}

cmd_chat() {
  local think=false body out
  if [ "${1:-}" = --think ]; then think=true; shift; fi
  [ $# -gt 0 ] || die 'usage: ./huihui.sh chat [--think] "your prompt"'
  TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
  jq -n --arg model "$NAME" --arg p "$*" --argjson think "$think" --argjson max "${MAX_TOKENS:-1024}" \
    '{model:$model,messages:[{role:"user",content:$p}],max_tokens:$max,chat_template_kwargs:{enable_thinking:$think}}' > "$TMP/in.json"
  aws sagemaker-runtime invoke-endpoint --endpoint-name "$NAME" --content-type application/json \
    --cli-read-timeout 70 --body "fileb://$TMP/in.json" "$TMP/out.json" >/dev/null
  jq -r '.choices[0] | (.message.content // "(no answer text)"),
    (if .finish_reason=="length" then "[cut off: raise MAX_TOKENS]" else empty end)' "$TMP/out.json"
}

# Prints a bearer token for OpenAI-compatible clients. Your own credentials may be
# able to do far more, so it is signed with temporary ones limited to this endpoint.
cmd_token() {
  local hours="${TOKEN_HOURS:-8}" seconds policy creds
  [[ "$hours" =~ ^([1-9]|1[0-2])$ ]] || die "TOKEN_HOURS must be a whole number from 1 to 12"
  command -v python3 >/dev/null || die "python3 is not installed"
  seconds=$((hours * 3600))
  policy="$(jq -nc --arg ep "arn:aws:sagemaker:$REGION:$ACCOUNT:endpoint/$NAME" '{Version:"2012-10-17",Statement:[
    {Effect:"Allow",Action:"sagemaker:InvokeEndpoint",Resource:$ep},
    {Effect:"Allow",Action:"sagemaker:CallWithBearerToken",Resource:"*"}]}')"
  creds="$(aws sts get-federation-token --name huihui-client --duration-seconds "$seconds" \
    --policy "$policy" --query Credentials --output json)" \
    || die "couldn't get limited credentials. This needs an IAM user's access key, not a role or SSO login."
  AWS_ACCESS_KEY_ID="$(jq -r .AccessKeyId <<<"$creds")" \
  AWS_SECRET_ACCESS_KEY="$(jq -r .SecretAccessKey <<<"$creds")" \
  AWS_SESSION_TOKEN="$(jq -r .SessionToken <<<"$creds")" \
    python3 "$HERE/sagemaker_token.py" "$REGION" "$seconds"
}

cmd_status() {
  echo "endpoint:    $NAME ($(endpoint_status))"
  if model_in_s3; then echo "model in S3: yes, s3://$BUCKET/$PREFIX"; else echo "model in S3: no"; fi
}

cmd_logs() { aws logs tail "/aws/sagemaker/Endpoints/$NAME" --since "${SINCE:-1h}" "$@"; }

# Stops GPU billing. The model files stay in S3 for the next launch.
cmd_destroy() {
  local status c m
  status="$(endpoint_status)"
  # SageMaker refuses to delete an endpoint until it has finished starting or failed.
  while [ "$status" = Creating ] || [ "$status" = Updating ]; do
    say "endpoint is $status and can't be deleted yet. Waiting; keep this running."
    sleep 30
    status="$(endpoint_status)"
  done
  case "$status" in
    None|Deleting) ;;
    *) say "deleting endpoint $NAME"; aws sagemaker delete-endpoint --endpoint-name "$NAME" ;;
  esac
  while status="$(endpoint_status)"; [ "$status" != None ]; do sleep 5; done
  # Only names this script generates: NAME followed by an 8-character hash.
  for c in $(aws sagemaker list-endpoint-configs --name-contains "$NAME-" --query 'EndpointConfigs[].EndpointConfigName' --output text); do
    if [[ "$c" =~ ^$NAME-[0-9a-f]{8}$ ]]; then aws sagemaker delete-endpoint-config --endpoint-config-name "$c"; fi
  done
  for m in $(aws sagemaker list-models --name-contains "$NAME-" --query 'Models[].ModelName' --output text); do
    if [[ "$m" =~ ^$NAME-[0-9a-f]{8}$ ]]; then aws sagemaker delete-model --model-name "$m"; fi
  done
  say "endpoint removed and GPU billing stopped. The S3 copy is kept (about \$1.30/month)."
}

usage() {
  cat <<'USAGE'
usage: ./huihui.sh COMMAND

  up                       copy the model to S3 if it isn't there, then launch the endpoint
  chat [--think] "prompt"  send a prompt (MAX_TOKENS=1024 by default)
  token                    print an 8-hour token for OpenAI-compatible clients (TOKEN_HOURS=1-12)
  status                   show the endpoint and S3 state
  logs [--follow]          show the endpoint's container logs
  destroy                  delete the endpoint and stop GPU billing; keeps the S3 copy
USAGE
}

case "${1:-help}" in
  up|chat|token|status|logs|destroy) cmd="$1"; shift; init; "cmd_$cmd" "$@" ;;
  help|-h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
