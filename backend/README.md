# Backend API

Check out the [API documentation](../docs/en/developer_guidelines/backend.md) for details on the backend API.

## Run

```sh
make up
```

`make up` starts the DB, storage and otel-collector. `make infra-up` starts only the DB and storage, and `make infra-down` stops only those, and `make infra-status` shows whether they are running (it fails only when the state is unknown; run `uv run oqtopus-cloud-infra status` to get the exit code); `make down` removes all containers and the network of this compose project. The data of the DB and the storage lives in volumes and survives `stop` and `down`; to discard it, run `docker compose --profile minio down -v`.

- user API

  ```sh
  make run-user
  ```

- provider API

  ```sh
  make run-provider
  ```

### Local SeaweedFS

The `seaweedfs` service of `compose.yaml` runs `weed mini`: the master, volume server, filer, S3 gateway and Admin UI in one container. All of its state lives under `/data` in the container.

#### Where the data is kept

By default, `/data` is the Docker named volume `seaweedfs-data`. Nothing has to be prepared. The image's entrypoint starts as root, makes the `seaweed` user (UID/GID 1000) own `/data` and then runs SeaweedFS as that user, so the UID of the host user does not matter.

To keep the data in a host directory instead, add `compose.seaweedfs-host-dir.yaml` to the compose files. It replaces the named volume with a bind mount of `STORAGE_SEAWEEDFS_DATA_DIR` (default `./data/seaweedfs`, relative to `backend/`) and runs SeaweedFS as `LOCAL_UID:LOCAL_GID`, so the files are owned by the host user.

1. Select the override file with `COMPOSE_FILE`. Put it in `backend/.env` (ignored by git), which docker compose reads in this directory, so that `make`, `oqtopus-cloud-infra` (and so `oqtopus-cli`) and plain `docker compose` commands all use the same storage:

   ```sh
   COMPOSE_FILE=compose.yaml:compose.seaweedfs-host-dir.yaml
   # Only needed when not started through make, which sets them from `id -u` / `id -g`:
   LOCAL_UID=1000
   LOCAL_GID=1000
   # Optional; the default is ./data/seaweedfs
   # STORAGE_SEAWEEDFS_DATA_DIR=/path/to/seaweedfs-data
   ```

   Exporting the same variables in the shell works as well, as long as every docker compose command of this project sees them. When you pass `-f` to docker compose, `COMPOSE_FILE` is ignored: pass `-f compose.seaweedfs-host-dir.yaml` too.

   `STORAGE_SEAWEEDFS_DATA_DIR` and the capacity settings below are resolved in this order, the same way for `make`, `oqtopus-cli` and plain `docker compose`:

   1. the make command line (`make up STORAGE_SEAWEEDFS_DATA_DIR=...`)
   2. the environment
   3. `backend/.env`
   4. the default in the compose file

   The Makefile does not set these variables, so that a value in `backend/.env` is not shadowed when starting through `make`. Keep the value in `backend/.env` to have every way of starting use the same directory: a value given only on the command line or in one shell applies only there.

2. Create the directory as the host user before the first start:

   ```sh
   make seaweedfs-data-dir
   ```

   It creates the directory the bind mount resolves to, in the order above (it asks docker compose for it), and prints it. This is `mkdir -p` and does not change an existing directory. Docker does not create a missing directory for this mount (`create_host_path: false`): `make up` fails with a "bind source path does not exist" error instead of creating a directory owned by root that SeaweedFS could not write to. The directory must be writable by `LOCAL_UID:LOCAL_GID`.

3. Start as usual (`make up`).

Keep a custom directory under `backend/data/` or outside the repository. The API images are built with the repository root as the context, and only `backend/data/` is excluded from it (`.dockerignore`); the data of a directory elsewhere in the repository would be copied into the images.

Switching between the named volume and a host directory does not move the data. Each start with SeaweedFS keeps using whichever storage is selected at that time. To move the data, stop SeaweedFS and copy the contents of `/data` yourself.

#### Capacity

The capacity is `STORAGE_SEAWEEDFS_VOLUME_MAX` (the number of volumes, default `64`) times `STORAGE_SEAWEEDFS_VOLUME_SIZE_LIMIT_MB` (the size of one volume, default `1024`), 64GB by default. Each bucket uses at least one volume, so `STORAGE_SEAWEEDFS_VOLUME_MAX` also bounds the number of buckets. Both are resolved in the same order as `STORAGE_SEAWEEDFS_DATA_DIR` above, so they can be set in `backend/.env`, in the environment or on the make command line:

```sh
STORAGE_SEAWEEDFS_VOLUME_MAX=128 make up
make up STORAGE_SEAWEEDFS_VOLUME_MAX=128
```

A new value takes effect when the `seaweedfs` container is recreated, which `make up` does when the command line changed.

#### `mini.options`

On every start, `weed mini` writes the options given on its command line to `/data/mini.options`, and on the next start it reads the file back. A command-line option takes precedence over the file, but only when its value differs from the option's built-in default. Therefore:

- An option removed from `compose.yaml` stays in effect through `mini.options`.
- Setting an option back to its built-in default value (e.g. `-master.volumeSizeLimitMB=128`) does not override the value in `mini.options`.
- `mini.options` contains the Admin UI password in plain text.

To reset the options, stop SeaweedFS (`make infra-down`), delete or edit `mini.options` in the data directory (for the named volume, through a container that mounts it), and start it again.

#### Admin UI

The Admin UI is at <http://localhost:23646>. Log in as `admin` with `STORAGE_SEAWEEDFS_PASSWORD` (`devadmin123` by default). The port is published on `127.0.0.1` only; it is not reachable from other hosts. The master UI (<http://localhost:9333>), the filer UI (<http://localhost:9001>) and the S3 API (<http://localhost:8333>) are published as before.

#### Backup and upgrade

- Back up the data with SeaweedFS stopped: the filer metadata is a LevelDB directory that must not be copied while it is in use. For a host directory:

  ```sh
  docker compose stop seaweedfs
  cp -a data/seaweedfs /path/to/backup
  docker compose start seaweedfs
  ```

- Data written by the former `weed server` setup is not guaranteed to be readable by `weed mini`. If you need it, export the objects before upgrading and upload them again afterwards, or start with an empty volume (`docker compose down -v` removes all the volumes of this project, the DB included).


### Start commands and uvicorn options

Each service has a command defined in `[project.scripts]` of `pyproject.toml`:

| Command | Service |
|---------|---------|
| `oqtopus-cloud-user-api` | User API |
| `oqtopus-cloud-provider-api` | Provider API |
| `oqtopus-cloud-admin-api` | Admin API |
| `oqtopus-cloud-user-signup-api` | User Signup API |
| `oqtopus-cloud-worker` | Pending jobs updater (local scheduler) |
| `oqtopus-cloud-infra` | Start, stop and inspect the local DB and storage |

> [!IMPORTANT]
> `oqtopus-cli` (`cloud-local`) depends on these command names. Renaming them is a breaking change.

The API commands accept any option of `uvicorn --help` through environment variables:

- `<SCOPE>_<OPTION>` sets it for one API (e.g. `USER_API_LOG_LEVEL=info`).
- `UVICORN_<OPTION>` sets it for all APIs. `<SCOPE>_<OPTION>` takes precedence.
- Only names of real uvicorn options are used; other variables with the same prefix (e.g. `USER_API_URL`) are ignored. An empty value is treated as unset.

`POWERTOOLS_SERVICE_NAME` and `POWERTOOLS_METRICS_NAMESPACE` can be set per API in the same way (`<SCOPE>_POWERTOOLS_SERVICE_NAME`, `<SCOPE>_POWERTOOLS_METRICS_NAMESPACE`). The default is the API's service name, e.g. `user-api`.

`SCOPE` is one of `USER_API`, `PROVIDER_API`, `ADMIN_API` or `USER_SIGNUP_API`.
Without any setting, the commands listen on `127.0.0.1` with reload disabled. The port has no default in the command and must be set with `<SCOPE>_PORT` (`make run-*` takes it from the Makefile: 8080 / 8888 / 8889 / 8890).
`make run-*` defaults to `HOST=0.0.0.0`, `RELOAD=true` and `LOG_LEVEL=debug`, which you can override:

```sh
make run-user USER_API_HOST=127.0.0.1 USER_API_LOG_LEVEL=info
```

### `oqtopus-cloud-infra`

`oqtopus-cloud-infra <start|stop|status>` starts, stops and inspects the local DB and object storage as one unit (job payloads and `device_info` live only in the storage, while the DB rows refer to them). Call it after `uv sync --no-dev`, with `uv run --no-sync oqtopus-cloud-infra ...`.

Input (environment variables):

| Variable | Meaning |
|----------|---------|
| `STORAGE_STACK` | Stack name: `seaweedfs` or `minio`. Unset, empty or unknown ends with exit code 6 (4 for `status`). There is no default in the command. |
| `COMPOSE_PROJECT_NAME` | The standard docker compose variable. |
| `DB_HOST`, `DB_NAME`, `DB_USERNAME`, `DB_PASSWORD`, `STORAGE_*` | Settings of the DB and of each stack. The caller exports them. `start` waits until `DB_HOST` (`host` or `host:port`; port 3306 if omitted) accepts connections, the address Alembic and the seed script connect to. |

`STORAGE_DRIVER` is set from `STORAGE_STACK` (any existing value is overwritten), here and in the API and worker commands. If `STORAGE_STACK` is unset, the API and worker commands leave `STORAGE_DRIVER` alone.

| Subcommand | Guarantee on exit code 0 |
|------------|--------------------------|
| `start` | The DB accepts connections, the schema is up to date and the initial data is seeded. Idempotent. Services of other stacks are stopped first. |
| `stop` | The DB and the storage containers of all stacks are stopped. The containers and the volumes (the data) are kept, and other containers and networks are untouched. Idempotent. |
| `status` | Reports the state through the exit code; stdout is for humans and its format is not part of the contract. |

Exit codes (LSB init-script conventions):

| Subcommand | Code | Meaning |
|------------|------|---------|
| `start` / `stop` | 0 | Success (also when already running / stopped) |
| `start` / `stop` | 1 | Generic error, including a timeout while waiting |
| any | 2 | Invalid arguments |
| `start` / `stop` | 5 | A required program (docker) is missing |
| `start` / `stop` | 6 | Missing configuration (`STORAGE_STACK` or a `DB_*` setting, including an invalid port in `DB_HOST`) |
| `status` | 0 | Running: the DB and the stack's main service are up |
| `status` | 3 | Stopped, including partially running |
| `status` | 4 | Unknown (docker unusable, invalid configuration) |

Logs go to stderr; stdout is used only for `status`. The one-shot init services (`seaweedfs-bucket-init`, `mc`) are not part of `status`. `oqtopus-cloud-infra` is depended on by `oqtopus-cli`; renaming it is a breaking change.
