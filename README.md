<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="logo/redam-logo-dark.svg">
    <img src="logo/redam-logo.svg" alt="Redam" width="349">
  </picture>
</p>

<p align="center">Relational database management.</p>

This is simple application to manage relational databases.

## Installation

### Debian

**Latest:**
```bash
cd /tmp && curl -sLO https://raw.githubusercontent.com/redam-app/app/refs/heads/master/build/linux/redam.deb && sudo dpkg -i redam.deb
```

or

```bash
curl -sLO https://raw.githubusercontent.com/redam-app/app/refs/heads/master/build/linux/linux-x64 && chmod +x linux-x64 && mv linux-x64 redam
```

**Specific version:**
```bash
cd /tmp && curl -sLO https://raw.githubusercontent.com/redam-app/app/refs/tags/1.0.0/build/linux/redam.deb && sudo dpkg -i redam.deb
```

or

```bash
curl -sLO https://raw.githubusercontent.com/redam-app/app/refs/tags/1.0.0/build/linux/linux-x64 && chmod +x linux-x64 && mv linux-x64 redam
```

## Configuration

Redam reads `env.ini` in the current directory. It lists the servers and their database components and is written
with the `env:init:*` commands:

```bash
redam env:init:server --name db --type docker --container project_database
redam env:init:database --serverName db --type mysql --dbVersion 8.4 --user app --password secret --name app
```

Server types:

| Type      | Runs the scripts                                                                  |
|-----------|-----------------------------------------------------------------------------------|
| `local`   | on this system                                                                    |
| `remote`  | on this system, against a database server on `--host`                             |
| `docker`  | inside the Docker container `--container` (`docker cp` and `docker exec`)         |
| `ssh`     | on `--host` over SSH (built-in SSH client)                                        |
| `seclib`  | on `--host` over SSH (currently the same as `ssh`)                                |
| `openssh` | on `--host` over SSH (`ssh`/`scp` binaries)                                       |

## Settings optimization

```bash
redam optimize-settings [--interval 600] [--memory 4G] [--memoryShare 75] [--apply] [--configFile <file>]
```

Checks the settings of MySQL and MariaDB servers against their workload and the limits of the system they run on, and
recommends better values: InnoDB buffer pool and redo log, connections, table and thread caches, temporary tables
(including MySQL's TempTable memory), sort buffer, key buffer, binary log cache and query cache, name resolution
(`skip_name_resolve`, only when no account depends on it) and the diagnostics that help find slow queries and deadlocks
(slow query log, `innodb_print_all_deadlocks`). Every increase is checked against the memory budget (`--memoryShare`
percent of the memory, detected from the system or the container limit, or given with `--memory`; the performance schema
is counted), the open files limit and the free disk space; where a limit prevents a better value, the report says which
limit to raise.

- Without `--interval`, the counters since the server start are used. With `--interval <seconds>`, the workload is
  measured while the application runs, e.g. during imports or peak hours.
- `--rootUser` / `--rootPassword` read the table sizes of all databases and are needed to change settings.
- `--apply` sets the recommended values: with `SET PERSIST` on MySQL 8.0+; on MariaDB and MySQL 5.7 with `SET GLOBAL`
  plus an entry in the option file given with `--configFile` (settings that need a restart only go there).
- Without `--apply`, the report ends with the statements to apply the values by hand.

## Update

```bash
redam update           # update to the latest release
redam update --check   # only check whether a newer release exists
```

The update replaces the running installation with the same kind of file from the latest release: the Debian package
(run it with `sudo`), the platform binary or the Phar.

## Development

### CS-Fixer ###
```bash
composer fix
```

### PHPStan ###
```bash
composer ps
```

### Phar ###

**Install**
```bash
composer global require humbug/box
```
**Compile**
```bash
composer phar
```

### Binary ###

**Install**
```bash
composer global require phpacker/phpacker
```
**Compile**
```bash
composer bin
```

### Debian package ###

**Compile**
```bash
composer deb
```

## Release

Releases are built by the GitHub Actions workflow `Release` (`.github/workflows/release.yml`) in a `cosyses/ubuntu`
container, no local containers are needed. It raises the version, runs `composer build`, commits the built files,
tags the version, pushes and creates the GitHub release. Commit and push first, then start it with:

```bash
./release.sh [major|minor|patch] ["message"]   # default: patch, message: subject of the last commit
```

The script waits for the run and pulls the release commit afterwards. Without the script:
`gh workflow run release.yml --ref master -f bump=patch -f message="..."`.
