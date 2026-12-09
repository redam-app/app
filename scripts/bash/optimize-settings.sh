#!/bin/bash -e

scriptName="${0##*/}"

usage()
{
cat >&2 << EOF

usage: ${scriptName} options

Checks the settings of a MySQL or MariaDB server against its workload and the limits of the system it runs on
(memory, open files, disk space) and recommends better values. With --apply, the recommended values are set:
with SET PERSIST on MySQL 8.0+, otherwise with SET GLOBAL plus an entry in the option file given with --configFile.

OPTIONS:
  --databaseHost          Host of the database server (default: 127.0.0.1)
  --databasePort          Port of the database server (default: 3306)
  --databaseUser          Database user
  --databasePassword      Password of the database user
  --databaseRootUser      User with privileges to read all table sizes and change settings (default: database user)
  --databaseRootPassword  Password of that user
  --interval              Seconds to measure the current workload, 0 uses the counters since the server start
  --memory                Memory available to the database server, e.g. 4G (default: detected)
  --memoryShare           Percent of that memory the database server may use (default: 75)
  --apply                 Apply the recommended settings
  --configFile            Option file to write settings to where SET PERSIST is not available
  --remote                The database server runs on another system, system limits can not be detected

Example: ${scriptName} --databaseUser root --databasePassword secret --interval 600
EOF
}

currentPath="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

databaseHost=
databasePort=
databaseUser=
databasePassword=
databaseRootUser=
databaseRootPassword=
interval=
memory=
memoryShare=
apply=
configFile=
remote=

if [[ -f prepare-parameters.sh ]]; then
  source prepare-parameters.sh
elif [[ -f /tmp/prepare-parameters.sh ]]; then
  source /tmp/prepare-parameters.sh
elif [[ -f "${currentPath}/prepare-parameters.sh" ]]; then
  source "${currentPath}/prepare-parameters.sh"
fi

if [[ -z "${databaseHost}" ]] || [[ "${databaseHost}" == "localhost" ]]; then
  databaseHost="127.0.0.1"
fi

if [[ -z "${databasePort}" ]]; then
  databasePort="3306"
fi

if [[ -n "${databaseRootUser}" ]]; then
  databaseUser="${databaseRootUser}"
  databasePassword="${databaseRootPassword}"
fi

if [[ -z "${databaseUser}" ]]; then
  >&2 echo "No database user specified!"
  usage
  exit 1
fi

if [[ -z "${interval}" ]]; then
  interval=0
fi

if [[ -z "${memoryShare}" ]]; then
  memoryShare=75
fi

if [[ ! "${interval}" =~ ^[0-9]+$ ]]; then
  >&2 echo "Invalid interval specified: ${interval}"
  exit 1
fi

if [[ ! "${memoryShare}" =~ ^[0-9]+$ ]] || [[ "${memoryShare}" -lt 10 ]] || [[ "${memoryShare}" -gt 95 ]]; then
  >&2 echo "Invalid memory share specified (10-95): ${memoryShare}"
  exit 1
fi

if [[ "${apply}" == 1 ]]; then
  apply="yes"
else
  apply="no"
fi

if [[ "${remote}" == 1 ]]; then
  remote="yes"
else
  remote="no"
fi

if [[ -n "${configFile}" ]] && [[ "${remote}" == "yes" ]]; then
  >&2 echo "An option file can only be written on the system of the database server, not with a remote server"
  exit 1
fi

clientOptions=()
if [[ -n "$(command -v mariadb)" ]]; then
  client="mariadb"
  # since MariaDB 11.4 the client verifies the server certificate and warns on every call when it can not
  clientOptions+=("--skip-ssl-verify-server-cert")
elif [[ -n "$(command -v mysql)" ]]; then
  client="mysql"
else
  >&2 echo "No MySQL or MariaDB client found"
  exit 1
fi

export MYSQL_PWD="${databasePassword}"

sql()
{
  "${client}" "${clientOptions[@]}" -h"${databaseHost}" -P"${databasePort}" -u"${databaseUser}" -N -B -e "${1}"
}

# Size helpers ---------------------------------------------------------------------------------------------------------

human()
{
  awk -v b="${1}" 'BEGIN { split("B K M G T", u, " "); i = 1; while (b >= 1024 && i < 5) { b /= 1024; i++ }
    if (i == 1) { printf "%d%s", b, u[i] } else { printf "%.1f%s", b, u[i] } }'
}

toBytes()
{
  local value="${1^^}"
  local number="${value%[KMGT]}"
  case "${value: -1}" in
    K) echo $((number * 1024));;
    M) echo $((number * 1024 * 1024));;
    G) echo $((number * 1024 * 1024 * 1024));;
    T) echo $((number * 1024 * 1024 * 1024 * 1024));;
    *) echo "${number}";;
  esac
}

roundUp()
{
  echo $(( (${1} + ${2} - 1) / ${2} * ${2} ))
}

roundDown()
{
  echo $(( ${1} / ${2} * ${2} ))
}

percent()
{
  awk -v a="${1}" -v b="${2}" 'BEGIN { if (b > 0) { printf "%.1f%%", a * 100 / b } else { printf "0%%" } }'
}

duration()
{
  local seconds="${1}"
  if [[ "${seconds}" -ge 86400 ]]; then
    echo "$((seconds / 86400))d $((seconds % 86400 / 3600))h"
  elif [[ "${seconds}" -ge 3600 ]]; then
    echo "$((seconds / 3600))h $((seconds % 3600 / 60))m"
  else
    echo "$((seconds / 60))m $((seconds % 60))s"
  fi
}

# Server state ---------------------------------------------------------------------------------------------------------

if ! sql "SELECT 1" > /dev/null; then
  >&2 echo "Could not connect to the database server at ${databaseHost}:${databasePort} as ${databaseUser}"
  exit 1
fi

declare -A variables
declare -A status
declare -A statusBefore

while IFS=$'\t' read -r name value; do
  variables["${name,,}"]="${value}"
done < <(sql "SHOW GLOBAL VARIABLES")

readStatus()
{
  local -n target="${1}"
  local name
  local value
  while IFS=$'\t' read -r name value; do
    target["${name,,}"]="${value}"
  done < <(sql "SHOW GLOBAL STATUS")
}

# numeric value of a variable, 0 if it does not exist on this server version
var()
{
  local value="${variables[${1}]}"
  if [[ "${value}" =~ ^[0-9]+$ ]]; then
    echo "${value}"
  else
    echo 0
  fi
}

hasVar()
{
  [[ -n "${variables[${1}]+isset}" ]]
}

stat()
{
  local value="${status[${1}]}"
  if [[ "${value}" =~ ^[0-9]+$ ]]; then
    echo "${value}"
  else
    echo 0
  fi
}

# change of a status counter over the measured period
delta()
{
  local after
  after=$(stat "${1}")
  if [[ "${interval}" -gt 0 ]]; then
    local before="${statusBefore[${1}]}"
    if [[ ! "${before}" =~ ^[0-9]+$ ]]; then
      before=0
    fi
    echo $((after - before))
  else
    echo "${after}"
  fi
}

perHour()
{
  echo $(( ${1} * 3600 / seconds ))
}

versionString="${variables[version]}"
if [[ "${versionString,,}" == *mariadb* ]] || [[ "${variables[version_comment],,}" == *mariadb* ]]; then
  product="MariaDB"
  isMariaDB="yes"
else
  product="MySQL"
  isMariaDB="no"
fi

versionParts="${versionString%%-*}"
IFS=. read -r versionMajor versionMinor versionPatch <<< "${versionParts}"
versionPatch="${versionPatch%%[^0-9]*}"
version=$((versionMajor * 10000 + versionMinor * 100 + ${versionPatch:-0}))

if [[ "${isMariaDB}" == "no" ]] && [[ "${version}" -ge 80000 ]]; then
  canPersist="yes"
else
  canPersist="no"
fi

if [[ "${interval}" -gt 0 ]]; then
  readStatus statusBefore
  echo "Measuring the workload for $(duration "${interval}")"
  sleep "${interval}"
fi

readStatus status

uptime=$(stat uptime)
if [[ "${interval}" -gt 0 ]]; then
  seconds="${interval}"
  measured="over the last $(duration "${interval}")"
else
  seconds="${uptime}"
  measured="since the server start $(duration "${uptime}") ago"
fi
if [[ "${seconds}" -lt 1 ]]; then
  seconds=1
fi

# System limits --------------------------------------------------------------------------------------------------------

memoryBytes=0
memorySource=
cpus=
openFilesHard=
dataDirectoryFree=

if [[ -n "${memory}" ]]; then
  memoryBytes=$(toBytes "${memory}")
  memorySource="specified"
elif [[ "${remote}" == "no" ]] && [[ -r /proc/meminfo ]]; then
  memoryBytes=$(( $(awk '/^MemTotal:/ { print $2 }' /proc/meminfo) * 1024 ))
  memorySource="system"

  # a container sees the memory of the host in /proc/meminfo, its own limit is in the cgroup
  cgroupLimit=
  if [[ -r /sys/fs/cgroup/memory.max ]]; then
    cgroupLimit=$(cat /sys/fs/cgroup/memory.max)
  elif [[ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]]; then
    cgroupLimit=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
  fi
  if [[ "${cgroupLimit}" =~ ^[0-9]+$ ]] && [[ "${cgroupLimit}" -lt "${memoryBytes}" ]]; then
    memoryBytes="${cgroupLimit}"
    memorySource="container limit"
  fi
fi

if [[ "${remote}" == "no" ]]; then
  if [[ -n "$(command -v nproc)" ]]; then
    cpus=$(nproc)
  fi

  serverPid=
  for process in /proc/[0-9]*; do
    if [[ -r "${process}/comm" ]]; then
      processName=$(cat "${process}/comm" 2>/dev/null || true)
      if [[ "${processName}" == "mysqld" ]] || [[ "${processName}" == "mariadbd" ]]; then
        serverPid="${process##*/}"
        break
      fi
    fi
  done
  if [[ -n "${serverPid}" ]] && [[ -r "/proc/${serverPid}/limits" ]]; then
    openFilesHard=$(awk '/^Max open files/ { print $5 }' "/proc/${serverPid}/limits")
  fi

  dataDirectory="${variables[datadir]}"
  if [[ -n "${dataDirectory}" ]] && [[ -d "${dataDirectory}" ]]; then
    dataDirectoryFree=$(( $(df -Pk "${dataDirectory}" | awk 'NR == 2 { print $4 }') * 1024 ))
  fi
fi

budget=0
if [[ "${memoryBytes}" -gt 0 ]]; then
  budget=$((memoryBytes * memoryShare / 100))
fi

openFilesLimit=$(var open_files_limit)

# Data -----------------------------------------------------------------------------------------------------------------

innodbSize=0
innodbTables=0
myisamIndexSize=0
tableCount=0

# MySQL 8.0+ caches the table statistics of information_schema for a day by default, too old for growing data
freshStatistics=
if [[ "${isMariaDB}" == "no" ]] && [[ "${version}" -ge 80000 ]]; then
  freshStatistics="SET SESSION information_schema_stats_expiry = 0; "
fi

while IFS=$'\t' read -r engine tables size indexSize; do
  tableCount=$((tableCount + tables))
  if [[ "${engine}" == "InnoDB" ]]; then
    innodbSize="${size}"
    innodbTables="${tables}"
  elif [[ "${engine}" == "MyISAM" ]]; then
    myisamIndexSize="${indexSize}"
  fi
done < <(sql "${freshStatistics}SELECT ENGINE, COUNT(*), COALESCE(SUM(DATA_LENGTH + INDEX_LENGTH), 0), COALESCE(SUM(INDEX_LENGTH), 0)
  FROM information_schema.TABLES WHERE TABLE_TYPE = 'BASE TABLE'
  AND TABLE_SCHEMA NOT IN ('information_schema', 'performance_schema') AND ENGINE IS NOT NULL GROUP BY ENGINE")

# Recommendations ------------------------------------------------------------------------------------------------------

recommendationNames=()
recommendationCurrent=()
recommendationValues=()
recommendationReasons=()
recommendationDynamic=()
recommendationKinds=()
limits=()
notes=()

recommend()
{
  local name="${1}"
  local value="${2}"
  local kind="${3}"
  local dynamic="${4}"
  local reason="${5}"

  recommendationNames+=("${name}")
  recommendationCurrent+=("${variables[${name}]}")
  recommendationValues+=("${value}")
  recommendationKinds+=("${kind}")
  recommendationDynamic+=("${dynamic}")
  recommendationReasons+=("${reason}")

  # later checks and the memory calculation work with the recommended value
  variables["${name}"]="${value}"
}

perConnectionMemory()
{
  local size=$(( $(var sort_buffer_size) + $(var join_buffer_size) + $(var read_buffer_size) \
    + $(var read_rnd_buffer_size) + $(var thread_stack) + $(var net_buffer_length) ))
  if [[ "${variables[log_bin]}" == "ON" ]]; then
    size=$((size + $(var binlog_cache_size)))
  fi
  echo "${size}"
}

globalMemory()
{
  local size=$(( $(var innodb_buffer_pool_size) + $(var innodb_log_buffer_size) + $(var key_buffer_size) \
    + $(var aria_pagecache_buffer_size) ))
  if [[ "${variables[query_cache_type]}" != "OFF" ]]; then
    size=$((size + $(var query_cache_size)))
  fi
  echo "${size}"
}

# largest in-memory temporary table of a query
temporaryTableLimit()
{
  local size
  size=$(var tmp_table_size)
  # max_heap_table_size only limits MEMORY tables, which MySQL 8.0+ no longer uses for internal temporary tables
  if [[ "${variables[internal_tmp_mem_storage_engine]}" != "TempTable" ]] && [[ $(var max_heap_table_size) -lt "${size}" ]]; then
    size=$(var max_heap_table_size)
  fi
  echo "${size}"
}

temporaryTableMemory()
{
  local size
  size=$(temporaryTableLimit)
  # MySQL 8.0+ keeps internal temporary tables of all connections in the TempTable engine, up to temptable_max_ram
  if [[ "${variables[internal_tmp_mem_storage_engine]}" == "TempTable" ]]; then
    size=$((size + $(var temptable_max_ram)))
  fi
  echo "${size}"
}

# memory the server can use when the given number of connections each use their buffers
memoryFor()
{
  echo $(( $(globalMemory) + ${1} * $(perConnectionMemory) + $(temporaryTableMemory) + performanceSchemaMemory ))
}

# the performance schema allocates its memory at startup and as needed, its current size is what it takes
performanceSchemaMemory=0
performanceSchemaKnown="off"
if [[ "${variables[performance_schema]}" == "ON" ]]; then
  performanceSchemaKnown="yes"
  performanceSchemaMemory=$(sql "SELECT COALESCE(SUM(CURRENT_NUMBER_OF_BYTES_USED), 0)
    FROM performance_schema.memory_summary_global_by_event_name
    WHERE EVENT_NAME LIKE 'memory/performance_schema/%'" 2>/dev/null || true)
  if [[ ! "${performanceSchemaMemory}" =~ ^[0-9]+$ ]]; then
    performanceSchemaMemory=0
    performanceSchemaKnown="no"
  fi
fi

maxUsedConnections=$(stat max_used_connections)
megabyte=$((1024 * 1024))

# The key buffer only caches MyISAM indexes
keyBuffer=$(var key_buffer_size)
keyBufferNeeded=$(roundUp $((myisamIndexSize * 12 / 10 + 1)) "${megabyte}")
if [[ "${keyBufferNeeded}" -lt $((8 * megabyte)) ]]; then
  keyBufferNeeded=$((8 * megabyte))
fi
if [[ "${keyBuffer}" -gt $((keyBufferNeeded * 2)) ]] && [[ "${keyBuffer}" -gt $((16 * megabyte)) ]]; then
  recommend key_buffer_size "${keyBufferNeeded}" bytes yes \
    "only $(human "${myisamIndexSize}") of MyISAM indexes, the memory serves InnoDB better"
fi

# The query cache serializes all queries on one mutex and was removed in MySQL 8.0
if hasVar query_cache_type && [[ "${variables[query_cache_type]}" != "OFF" ]] && [[ $(var query_cache_size) -gt 0 ]]; then
  queryCacheHits=$(delta qcache_hits)
  selects=$(delta com_select)
  queryCachePrunes=$(delta qcache_lowmem_prunes)
  if [[ $((queryCacheHits + selects)) -gt 0 ]] && [[ $((queryCacheHits * 100 / (queryCacheHits + selects))) -lt 20 ]]; then
    recommend query_cache_type OFF text yes \
      "only $(percent "${queryCacheHits}" $((queryCacheHits + selects))) of the selects are answered from the cache"
    recommend query_cache_size 0 bytes yes "the query cache is turned off"
  elif [[ $(perHour "${queryCachePrunes}") -gt 1000 ]]; then
    notes+=("The query cache drops $(perHour "${queryCachePrunes}") queries per hour for lack of memory, but answers \
$(percent "${queryCacheHits}" $((queryCacheHits + selects))) of the selects: turn it off if the server has many \
concurrent connections")
  fi
fi

# Connections
maxConnections=$(var max_connections)
connectionErrors=$(delta connection_errors_max_connections)
if [[ "${connectionErrors}" -gt 0 ]] || [[ $((maxUsedConnections * 100)) -ge $((maxConnections * 90)) ]]; then
  wantedConnections=$(roundUp $((maxUsedConnections * 3 / 2 + 1)) 10)
  if [[ "${wantedConnections}" -le "${maxConnections}" ]]; then
    wantedConnections=$((maxConnections + 10))
  fi
  possibleConnections="${wantedConnections}"
  if [[ "${budget}" -gt 0 ]]; then
    perConnection=$(perConnectionMemory)
    possibleByMemory=$(( (budget - $(globalMemory) - $(temporaryTableMemory)) / perConnection ))
    if [[ "${possibleByMemory}" -lt "${possibleConnections}" ]]; then
      possibleConnections="${possibleByMemory}"
    fi
  fi
  possibleByFiles=$((openFilesLimit - 10 - 2 * $(var table_open_cache)))
  if [[ "${openFilesLimit}" -gt 0 ]] && [[ "${possibleByFiles}" -lt "${possibleConnections}" ]]; then
    possibleConnections="${possibleByFiles}"
  fi
  if [[ "${connectionErrors}" -gt 0 ]]; then
    reason="${connectionErrors} connections were refused, up to ${maxUsedConnections} were used at once"
  else
    reason="up to ${maxUsedConnections} of ${maxConnections} connections were used at once"
  fi
  if [[ "${possibleConnections}" -gt "${maxConnections}" ]]; then
    recommend max_connections "${possibleConnections}" count yes "${reason}"
  else
    limits+=("max_connections: ${reason}, but memory or open files allow no more: give the server more memory or \
open files, or reduce the connections of the applications (connection pools, persistent connections)")
  fi
fi

# Table caches
tableOpenCache=$(var table_open_cache)
openedTablesPerHour=$(perHour "$(delta opened_tables)")
if [[ $(stat open_tables) -ge $((tableOpenCache * 95 / 100)) ]] && [[ "${openedTablesPerHour}" -gt 100 ]]; then
  wantedTableCache=$((tableOpenCache * 2))
  possibleTableCache="${wantedTableCache}"
  if [[ "${openFilesLimit}" -gt 0 ]]; then
    possibleByFiles=$(( (openFilesLimit - 10 - $(var max_connections)) / 2 ))
    if [[ "${possibleByFiles}" -lt "${possibleTableCache}" ]]; then
      possibleTableCache="${possibleByFiles}"
    fi
  fi
  reason="the cache is full and ${openedTablesPerHour} tables are opened per hour"
  if [[ "${possibleTableCache}" -gt "${tableOpenCache}" ]]; then
    recommend table_open_cache "${possibleTableCache}" count yes "${reason}"
  fi
  if [[ "${possibleTableCache}" -lt "${wantedTableCache}" ]]; then
    limit="table_open_cache: ${reason}, ${wantedTableCache} would need more than the ${openFilesLimit} open files the \
server may use: raise the open files limit of the server process (LimitNOFILE in systemd, --ulimit nofile with Docker)"
    if [[ -n "${openFilesHard}" ]] && [[ "${openFilesHard}" != "unlimited" ]]; then
      limit="${limit}, its hard limit is ${openFilesHard}"
    fi
    limits+=("${limit}, then restart it")
  fi
fi

tableDefinitionCache=$(var table_definition_cache)
openedDefinitionsPerHour=$(perHour "$(delta opened_table_definitions)")
if [[ "${tableDefinitionCache}" -gt 0 ]] && [[ $(stat open_table_definitions) -ge $((tableDefinitionCache * 95 / 100)) ]] \
  && [[ "${openedDefinitionsPerHour}" -gt 100 ]]; then
  wantedDefinitionCache=$((tableDefinitionCache * 2))
  if [[ $((tableCount + 400)) -gt "${wantedDefinitionCache}" ]]; then
    wantedDefinitionCache=$((tableCount + 400))
  fi
  recommend table_definition_cache "${wantedDefinitionCache}" count yes \
    "the cache is full, ${openedDefinitionsPerHour} table definitions are read per hour for ${tableCount} tables"
fi

# Threads
if [[ "${variables[thread_handling]}" != "pool-of-threads" ]]; then
  connections=$(delta connections)
  threadsCreated=$(delta threads_created)
  threadCache=$(var thread_cache_size)
  if [[ "${connections}" -ge 100 ]] && [[ $((threadsCreated * 100)) -gt $((connections * 5)) ]]; then
    wantedThreadCache=$((threadCache * 2))
    if [[ "${maxUsedConnections}" -gt "${wantedThreadCache}" ]]; then
      wantedThreadCache="${maxUsedConnections}"
    fi
    if [[ "${wantedThreadCache}" -gt 256 ]]; then
      wantedThreadCache=256
    fi
    if [[ "${wantedThreadCache}" -gt "${threadCache}" ]]; then
      recommend thread_cache_size "${wantedThreadCache}" count yes \
        "$(percent "${threadsCreated}" "${connections}") of the connections needed a new thread"
    fi
  fi
fi

# Temporary tables
temporaryTables=$(delta created_tmp_tables)
temporaryDiskTables=$(delta created_tmp_disk_tables)
temporaryTableSize=$(temporaryTableLimit)
if [[ "${temporaryTables}" -ge 100 ]] && [[ $((temporaryDiskTables * 100)) -gt $((temporaryTables * 25)) ]] \
  && [[ "${temporaryTableSize}" -lt $((64 * megabyte)) ]]; then
  wantedTemporaryTableSize=$((temporaryTableSize * 2))
  if [[ "${wantedTemporaryTableSize}" -gt $((64 * megabyte)) ]]; then
    wantedTemporaryTableSize=$((64 * megabyte))
  fi
  reason="$(percent "${temporaryDiskTables}" "${temporaryTables}") of the temporary tables were written to disk \
(tables with TEXT or BLOB columns always are, before MySQL 8.0)"
  recommend tmp_table_size "${wantedTemporaryTableSize}" bytes yes "${reason}"
  if [[ "${isMariaDB}" == "yes" ]] || [[ "${version}" -lt 80000 ]] \
    || [[ "${variables[internal_tmp_mem_storage_engine]}" == "MEMORY" ]]; then
    recommend max_heap_table_size "${wantedTemporaryTableSize}" bytes yes "limits in-memory temporary tables as well"
  fi
fi

# Sorting
sorts=$(( $(delta sort_scan) + $(delta sort_range) ))
sortMergePasses=$(delta sort_merge_passes)
sortBuffer=$(var sort_buffer_size)
if [[ "${sorts}" -ge 1000 ]] && [[ $((sortMergePasses * 100)) -gt $((sorts * 10)) ]] \
  && [[ "${sortBuffer}" -lt $((2 * megabyte)) ]]; then
  recommend sort_buffer_size $((2 * megabyte)) bytes yes \
    "${sortMergePasses} merge passes for ${sorts} sorts, sorts do not fit into the buffer"
fi

fullJoins=$(delta select_full_join)
fullJoinsPerHour=$(perHour "${fullJoins}")
if [[ "${fullJoins}" -ge 10 ]] && [[ "${fullJoinsPerHour}" -gt 0 ]]; then
  notes+=("${fullJoinsPerHour} joins per hour use no index: that is solved with indexes, not with settings (find them \
with the slow query log and log_queries_not_using_indexes)")
fi

# Binary log cache: transactions that do not fit are written to a temporary file first
if [[ "${variables[log_bin]}" == "ON" ]]; then
  binlogCacheUse=$(delta binlog_cache_use)
  binlogCacheDiskUse=$(delta binlog_cache_disk_use)
  binlogCache=$(var binlog_cache_size)
  if [[ "${binlogCacheUse}" -ge 1000 ]] && [[ $((binlogCacheDiskUse * 100)) -gt $((binlogCacheUse * 10)) ]] \
    && [[ "${binlogCache}" -lt $((4 * megabyte)) ]]; then
    recommend binlog_cache_size $((binlogCache * 2)) bytes yes \
      "$(percent "${binlogCacheDiskUse}" "${binlogCacheUse}") of the transactions did not fit into the binary log cache"
  fi
fi

# Name resolution: a reverse DNS lookup for every new connection, unless all accounts use addresses
isAddressHost()
{
  local host="${1}"
  if [[ -z "${host}" ]] || [[ "${host}" == "localhost" ]] || [[ "${host}" =~ ^[0-9.%_/]+$ ]]; then
    return 0
  fi
  [[ "${host}" == *:* ]] && [[ "${host}" =~ ^[0-9a-fA-F:.%_/]+$ ]]
}

if [[ "${variables[skip_name_resolve]}" == "OFF" ]]; then
  reason="every new connection waits for a reverse DNS lookup of the client address"
  if accounts=$(sql "SELECT User, Host FROM mysql.user
    WHERE User NOT IN ('mysql.sys', 'mysql.session', 'mysql.infoschema', 'mariadb.sys')" 2>/dev/null); then
    nameAccounts=()
    declare -A localUsers
    declare -A networkUsers
    while IFS=$'\t' read -r accountUser accountHost; do
      if [[ -z "${accountUser}${accountHost}" ]]; then
        continue
      fi
      if ! isAddressHost "${accountHost}"; then
        nameAccounts+=("'${accountUser}'@'${accountHost}'")
      elif [[ "${accountHost}" == "localhost" ]]; then
        localUsers["${accountUser}"]=1
      elif [[ "${accountHost}" == "%" ]] || [[ "${accountHost}" == "127.0.0.1" ]] || [[ "${accountHost}" == "::1" ]]; then
        networkUsers["${accountUser}"]=1
      fi
    done <<< "${accounts}"
    # without name resolution, connections over TCP to 127.0.0.1 no longer match accounts for localhost
    localOnlyAccounts=()
    for accountUser in "${!localUsers[@]}"; do
      if [[ -z "${networkUsers[${accountUser}]+isset}" ]]; then
        localOnlyAccounts+=("'${accountUser}'@'localhost'")
      fi
    done
    if [[ "${#nameAccounts[@]}" -gt 0 ]]; then
      limits+=("skip_name_resolve: ${reason}, but the accounts ${nameAccounts[*]} use host names: change them to IP \
addresses or ranges first")
    elif [[ "${#localOnlyAccounts[@]}" -gt 0 ]]; then
      limits+=("skip_name_resolve: ${reason}, but connections over TCP to 127.0.0.1 would then no longer match the \
accounts ${localOnlyAccounts[*]}: add the same accounts for '127.0.0.1' first (Redam connects that way, too)")
    else
      recommend skip_name_resolve ON text no "${reason}, all accounts use addresses"
    fi
  else
    notes+=("Every new connection waits for a reverse DNS lookup of the client address: skip_name_resolve would avoid \
it, checking that all accounts use addresses needs --rootUser")
  fi
fi

# Slow query log: shows which queries to improve
slowQueries=$(delta slow_queries)
longQueryTime="${variables[long_query_time]%%.*}"
if [[ ! "${longQueryTime}" =~ ^[0-9]+$ ]]; then
  longQueryTime=10
fi
if [[ "${variables[slow_query_log]}" == "OFF" ]]; then
  if [[ "${slowQueries}" -gt 0 ]]; then
    reason="${slowQueries} queries took longer than ${longQueryTime}s, the log shows which"
  else
    reason="the log shows which queries are slow"
  fi
  recommend slow_query_log ON text yes "${reason} (${variables[slow_query_log_file]})"
fi
if [[ "${longQueryTime}" -ge 2 ]]; then
  recommend long_query_time 1 count yes "queries are only logged as slow after ${longQueryTime}s"
fi

# Deadlocks: details are only logged with innodb_print_all_deadlocks
if [[ "${variables[innodb_print_all_deadlocks]}" == "OFF" ]]; then
  # MariaDB counts them in its status, MySQL 8.0+ counts the deadlock errors the applications got (one deadlock can
  # abort several statements), before that only InnoDB's own metric is available
  deadlocks=
  if [[ -n "${status[innodb_deadlocks]+isset}" ]]; then
    deadlocks=$(delta innodb_deadlocks)
  elif [[ "${isMariaDB}" == "no" ]] && [[ "${version}" -ge 80000 ]]; then
    deadlocks=$(sql "SELECT SUM_ERROR_RAISED FROM performance_schema.events_errors_summary_global_by_error
      WHERE ERROR_NAME = 'ER_LOCK_DEADLOCK'" 2>/dev/null || true)
  fi
  if [[ ! "${deadlocks}" =~ ^[0-9]+$ ]]; then
    deadlocks=$(sql "SELECT COUNT FROM information_schema.INNODB_METRICS WHERE NAME = 'lock_deadlocks'" 2>/dev/null || true)
  fi
  if [[ "${deadlocks}" =~ ^[0-9]+$ ]] && [[ "${deadlocks}" -gt 0 ]]; then
    recommend innodb_print_all_deadlocks ON text yes \
      "${deadlocks} times a transaction was aborted because of a deadlock, the error log then shows the transactions involved"
  fi
fi

# InnoDB buffer pool: gets what the memory budget leaves after the other buffers
bufferPool=$(var innodb_buffer_pool_size)
chunkSize=$(var innodb_buffer_pool_chunk_size)
if [[ "${chunkSize}" -eq 0 ]]; then
  chunkSize=$((128 * megabyte))
fi
instances=$(var innodb_buffer_pool_instances)
if [[ "${instances}" -eq 0 ]]; then
  instances=1
fi
poolUnit=$((chunkSize * instances))

readRequests=$(delta innodb_buffer_pool_read_requests)
diskReads=$(delta innodb_buffer_pool_reads)
waitFree=$(delta innodb_buffer_pool_wait_free)
poolTarget=$(roundUp $((innodbSize * 5 / 4 + 1)) "${poolUnit}")
if [[ "${poolTarget}" -lt $((128 * megabyte)) ]]; then
  poolTarget=$(roundUp $((128 * megabyte)) "${poolUnit}")
fi

if [[ "${isMariaDB}" == "yes" ]]; then
  poolDynamic=$([[ "${version}" -ge 100202 ]] && echo yes || echo no)
else
  poolDynamic=$([[ "${version}" -ge 50705 ]] && echo yes || echo no)
fi

poolReasons=()
if [[ "${bufferPool}" -lt $((innodbSize * 11 / 10)) ]]; then
  poolReasons+=("$(human "${innodbSize}") of InnoDB data and indexes in ${innodbTables} tables do not fit")
fi
if [[ "${readRequests}" -ge 10000 ]] && [[ $((diskReads * 1000)) -gt "${readRequests}" ]]; then
  poolReasons+=("$(percent "${diskReads}" "${readRequests}") of the page reads go to disk")
fi
if [[ "${waitFree}" -gt 0 ]]; then
  poolReasons+=("${waitFree} times a query waited for a free page")
fi

if [[ "${#poolReasons[@]}" -gt 0 ]] && [[ "${poolTarget}" -gt "${bufferPool}" ]]; then
  reason=$(IFS=,; echo "${poolReasons[*]}")
  reason="${reason//,/, }"
  possiblePool="${poolTarget}"
  if [[ "${budget}" -gt 0 ]]; then
    otherMemory=$(( $(memoryFor "$(var max_connections)") - bufferPool ))
    possibleByMemory=$(roundDown $((budget - otherMemory)) "${poolUnit}")
    if [[ "${possibleByMemory}" -lt "${possiblePool}" ]]; then
      possiblePool="${possibleByMemory}"
    fi
  else
    notes+=("The memory of the system is unknown, so the buffer pool recommendation is not checked against it: \
specify it with --memory")
  fi
  if [[ "${possiblePool}" -gt "${bufferPool}" ]]; then
    recommend innodb_buffer_pool_size "${possiblePool}" bytes "${poolDynamic}" "${reason}"
  fi
  if [[ "${possiblePool}" -lt "${poolTarget}" ]]; then
    limits+=("innodb_buffer_pool_size: ${reason}, $(human "${poolTarget}") would be needed but the memory budget of \
$(human "${budget}") (${memoryShare}% of $(human "${memoryBytes}")) allows only $(human "$(var innodb_buffer_pool_size)"): \
give the server more memory, raise --memoryShare if nothing else runs on the system, or lower max_connections")
  fi
elif [[ "${budget}" -gt 0 ]] && [[ "${bufferPool}" -gt $((poolTarget * 2)) ]] \
  && [[ $(memoryFor "$(var max_connections)") -gt "${budget}" ]]; then
  recommend innodb_buffer_pool_size "${poolTarget}" bytes "${poolDynamic}" \
    "twice the size of the InnoDB data ($(human "${innodbSize}")) while the memory budget is exceeded"
fi

# InnoDB redo log: should hold about an hour of writes
redoWrittenPerHour=$(perHour "$(delta innodb_os_log_written)")
if hasVar innodb_redo_log_capacity; then
  redoName="innodb_redo_log_capacity"
  redoFiles=1
  redoCapacity=$(var innodb_redo_log_capacity)
  redoDynamic="yes"
else
  redoName="innodb_log_file_size"
  redoFiles=$(var innodb_log_files_in_group)
  if [[ "${redoFiles}" -eq 0 ]]; then
    redoFiles=1
  fi
  redoCapacity=$(( $(var innodb_log_file_size) * redoFiles ))
  if [[ "${isMariaDB}" == "yes" ]] && [[ "${version}" -ge 100900 ]]; then
    redoDynamic="yes"
  else
    redoDynamic="no"
  fi
fi
# the log should hold an hour of writes at peak times: a measured interval shows the current rate, the average since the
# start hides the peaks, so twice of it is taken
if [[ "${interval}" -gt 0 ]]; then
  redoNeeded="${redoWrittenPerHour}"
  reason="$(human "${redoWrittenPerHour}") per hour were written to the redo log, it holds $(human "${redoCapacity}")"
else
  redoNeeded=$((redoWrittenPerHour * 2))
  reason="on average $(human "${redoWrittenPerHour}") per hour are written to the redo log, it holds \
$(human "${redoCapacity}"), too little for peaks of twice that"
fi
if [[ "${redoNeeded}" -gt "${redoCapacity}" ]] && [[ "${redoNeeded}" -gt $((64 * megabyte)) ]]; then
  wantedRedo=$(roundUp "${redoNeeded}" $((64 * megabyte)))
  if [[ "${wantedRedo}" -gt $((16 * 1024 * megabyte)) ]]; then
    wantedRedo=$((16 * 1024 * megabyte))
  fi
  if [[ -n "${dataDirectoryFree}" ]] && [[ $((wantedRedo - redoCapacity)) -gt $((dataDirectoryFree / 2)) ]]; then
    limits+=("${redoName}: ${reason}, but the data directory has only $(human "${dataDirectoryFree}") free")
  else
    recommend "${redoName}" $((wantedRedo / redoFiles)) bytes "${redoDynamic}" "${reason}"
  fi
fi

logWaits=$(delta innodb_log_waits)
logBuffer=$(var innodb_log_buffer_size)
if [[ "${logWaits}" -gt 0 ]] && [[ "${logBuffer}" -lt $((256 * megabyte)) ]]; then
  if [[ "${isMariaDB}" == "no" ]] && [[ "${version}" -ge 80000 ]]; then
    logBufferDynamic="yes"
  else
    logBufferDynamic="no"
  fi
  recommend innodb_log_buffer_size $((logBuffer * 2)) bytes "${logBufferDynamic}" \
    "transactions waited ${logWaits} times for the log buffer to be written"
fi

# Memory with the recommended settings
peakMemory=$(memoryFor "$(var max_connections)")

# MySQL 8.4 reserves at least 1G for in-memory temporary tables, more than small servers have: larger temporary tables
# go to disk instead
temptableMaxRam=$(var temptable_max_ram)
if [[ "${budget}" -gt 0 ]] && [[ "${peakMemory}" -gt "${budget}" ]] \
  && [[ "${variables[internal_tmp_mem_storage_engine]}" == "TempTable" ]] && [[ "${temptableMaxRam}" -gt $((budget / 8)) ]]; then
  wantedTemptableRam=$(roundDown $((budget / 8)) $((16 * megabyte)))
  if [[ "${wantedTemptableRam}" -lt $((64 * megabyte)) ]]; then
    wantedTemptableRam=$((64 * megabyte))
  fi
  if [[ "${wantedTemptableRam}" -lt "${temptableMaxRam}" ]]; then
    recommend temptable_max_ram "${wantedTemptableRam}" bytes yes \
      "in-memory temporary tables may use $(human "${temptableMaxRam}"), too much for a $(human "${budget}") budget, \
larger ones go to disk instead"
    peakMemory=$(memoryFor "$(var max_connections)")
  fi
fi

usedMemory=$(memoryFor "${maxUsedConnections}")
if [[ "${budget}" -gt 0 ]] && [[ "${peakMemory}" -gt "${budget}" ]]; then
  if [[ "${usedMemory}" -le "${budget}" ]] && [[ $((maxUsedConnections * 2)) -lt $(var max_connections) ]]; then
    wantedConnections=$(roundUp $((maxUsedConnections * 2)) 10)
    if [[ "${wantedConnections}" -lt 50 ]]; then
      wantedConnections=50
    fi
    if [[ "${wantedConnections}" -lt $(var max_connections) ]] \
      && [[ $(memoryFor "${wantedConnections}") -le "${budget}" ]]; then
      recommend max_connections "${wantedConnections}" count yes \
        "all $(var max_connections) connections at once could use $(human "${peakMemory}") of a $(human "${budget}") \
budget, at most ${maxUsedConnections} were used"
      peakMemory=$(memoryFor "$(var max_connections)")
    fi
  fi
fi

if [[ "${memoryBytes}" -gt 0 ]] && [[ "${remote}" == "no" ]]; then
  # in a container only its own swap counts, /proc/meminfo shows the swap of the host
  if [[ "${memorySource}" == "container limit" ]] && [[ -r /sys/fs/cgroup/memory.swap.current ]]; then
    swapUsed=$(cat /sys/fs/cgroup/memory.swap.current)
    swapOwner="The container"
  else
    swapUsed=$(awk '/^SwapTotal:/ { total = $2 } /^SwapFree:/ { free = $2 } END { print (total - free) * 1024 }' /proc/meminfo)
    swapOwner="The system"
  fi
  if [[ "${swapUsed}" =~ ^[0-9]+$ ]] && [[ "${swapUsed}" -gt $((256 * megabyte)) ]]; then
    notes+=("${swapOwner} has swapped out $(human "${swapUsed}"): if that is the database server, it has too little memory")
  fi
fi

# Report ---------------------------------------------------------------------------------------------------------------

formatValue()
{
  if [[ "${2}" == "bytes" ]] && [[ "${1}" =~ ^[0-9]+$ ]]; then
    human "${1}"
  else
    echo "${1}"
  fi
}

echo ""
echo "Server: ${product} ${versionString}, workload measured ${measured}"
if [[ "${interval}" -eq 0 ]] && [[ "${uptime}" -lt 86400 ]]; then
  echo "        The server runs for less than a day, measure the current workload with --interval for reliable values"
fi
system="System:"
if [[ "${memoryBytes}" -gt 0 ]]; then
  system="${system} memory $(human "${memoryBytes}") (${memorySource}), budget ${memoryShare}% = $(human "${budget}")"
else
  system="${system} memory unknown (specify it with --memory)"
fi
if [[ -n "${cpus}" ]]; then
  system="${system}, ${cpus} CPUs"
fi
system="${system}, open files ${openFilesLimit}"
if [[ -n "${openFilesHard}" ]]; then
  system="${system} (process hard limit ${openFilesHard})"
fi
if [[ -n "${dataDirectoryFree}" ]]; then
  system="${system}, $(human "${dataDirectoryFree}") free for data"
fi
echo "${system}"
echo "Data:   $(human "${innodbSize}") InnoDB in ${innodbTables} tables, ${tableCount} tables in total"
if [[ -z "${databaseRootUser}" ]]; then
  echo "        Sizes cover only the databases the user ${databaseUser} can see, use --rootUser for all"
fi

echo ""
if [[ "${#recommendationNames[@]}" -eq 0 ]]; then
  echo "No setting needs a change for this workload."
else
  echo "Recommended settings:"
  for index in "${!recommendationNames[@]}"; do
    restart=
    if [[ "${recommendationDynamic[${index}]}" == "no" ]]; then
      restart=" (restart)"
    fi
    printf "  %-26s %10s -> %-10s %s%s\n" \
      "${recommendationNames[${index}]}" \
      "$(formatValue "${recommendationCurrent[${index}]}" "${recommendationKinds[${index}]}")" \
      "$(formatValue "${recommendationValues[${index}]}" "${recommendationKinds[${index}]}")" \
      "${recommendationReasons[${index}]}" \
      "${restart}"
  done
fi

if [[ "${#limits[@]}" -gt 0 ]]; then
  echo ""
  echo "Limits of the system:"
  for limit in "${limits[@]}"; do
    echo "  - ${limit}"
  done
fi

if [[ "${#notes[@]}" -gt 0 ]]; then
  echo ""
  echo "Notes:"
  for note in "${notes[@]}"; do
    echo "  - ${note}"
  done
fi

echo ""
memoryLine="Memory: up to $(human "${peakMemory}") with all $(var max_connections) connections, \
$(human "$(memoryFor "${maxUsedConnections}")") with the ${maxUsedConnections} used at most"
if [[ "${budget}" -gt 0 ]]; then
  memoryLine="${memoryLine}, budget $(human "${budget}")"
  if [[ "${peakMemory}" -gt "${budget}" ]]; then
    memoryLine="${memoryLine} (exceeded when all connections are used)"
  fi
fi
if [[ "${performanceSchemaKnown}" == "yes" ]]; then
  echo "${memoryLine}, including $(human "${performanceSchemaMemory}") of the performance schema"
elif [[ "${performanceSchemaKnown}" == "no" ]]; then
  echo "${memoryLine}, without the performance schema (its memory is not readable for ${databaseUser})"
else
  echo "${memoryLine}"
fi

if [[ "${#recommendationNames[@]}" -eq 0 ]]; then
  exit 0
fi

sqlValue()
{
  if [[ "${1}" =~ ^[0-9]+$ ]]; then
    echo "${1}"
  else
    echo "'${1}'"
  fi
}

statementFor()
{
  local index="${1}"
  local name="${recommendationNames[${index}]}"
  local value
  value=$(sqlValue "${recommendationValues[${index}]}")
  if [[ "${canPersist}" == "yes" ]]; then
    if [[ "${recommendationDynamic[${index}]}" == "yes" ]]; then
      echo "SET PERSIST ${name} = ${value}"
    else
      echo "SET PERSIST_ONLY ${name} = ${value}"
    fi
  elif [[ "${recommendationDynamic[${index}]}" == "yes" ]]; then
    echo "SET GLOBAL ${name} = ${value}"
  fi
}

writeConfig()
{
  local name="${1}"
  local value="${2}"
  if [[ ! -f "${configFile}" ]]; then
    mkdir -p "$(dirname "${configFile}")"
    printf "# Settings written by Redam (redam optimize-settings --apply)\n[mysqld]\n" > "${configFile}"
  fi
  if grep -qE "^${name}[[:space:]]*=" "${configFile}"; then
    sed -i -E "s/^${name}[[:space:]]*=.*/${name} = ${value}/" "${configFile}"
  else
    echo "${name} = ${value}" >> "${configFile}"
  fi
}

if [[ "${apply}" == "no" ]]; then
  echo ""
  echo "Apply them with --apply, or with:"
  for index in "${!recommendationNames[@]}"; do
    statement=$(statementFor "${index}")
    if [[ -n "${statement}" ]]; then
      echo "  ${statement};"
    fi
  done
  if [[ "${canPersist}" == "no" ]]; then
    echo "and in the option file of the server ([mysqld] section, --configFile writes it):"
    for index in "${!recommendationNames[@]}"; do
      echo "  ${recommendationNames[${index}]} = ${recommendationValues[${index}]}"
    done
  fi
  exit 0
fi

echo ""
echo "Applying settings:"
failed=0
restartNeeded=0
notPersisted=0
for index in "${!recommendationNames[@]}"; do
  name="${recommendationNames[${index}]}"
  value="${recommendationValues[${index}]}"
  statement=$(statementFor "${index}")

  if [[ -n "${statement}" ]]; then
    if sql "${statement}"; then
      echo "  ${statement}"
    else
      >&2 echo "  Failed: ${statement}"
      failed=1
      continue
    fi
  fi

  if [[ "${canPersist}" == "no" ]]; then
    if [[ -n "${configFile}" ]]; then
      writeConfig "${name}" "${value}"
      echo "  ${name} = ${value} written to: ${configFile}"
    elif [[ "${recommendationDynamic[${index}]}" == "yes" ]]; then
      notPersisted=1
    else
      echo "  ${name} needs a restart and can only be set in the option file, use --configFile"
      continue
    fi
  fi

  if [[ "${recommendationDynamic[${index}]}" == "no" ]]; then
    restartNeeded=1
  fi
done

if [[ "${notPersisted}" == 1 ]]; then
  echo ""
  echo "The settings are active but lost with the next restart: write them to the option file with --configFile"
fi
if [[ "${restartNeeded}" == 1 ]]; then
  echo ""
  echo "Some settings take effect after a restart of the server."
fi

exit "${failed}"
