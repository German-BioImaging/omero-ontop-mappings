#!/usr/bin/env bash
set -Eeuo pipefail
# default python binary used to install QLever if requested
PYTHON_BIN="${PYTHON_BIN:-python}"

# Temporary working directory for Cookiecutter
OUT="tmp"
SETTINGS="${SETTINGS:-omero-ontop-config}"
BASE_DIR="omero-ontop-mappings"

# 1) Ensure tmp exists  and remove any old content
if [[ -d "$OUT" ]]; then
  rm -rf "$OUT"
fi
mkdir -p "$OUT"

# new configuration of visility filter, use public-data as default instead of child>=0, which is too broad. 

choose_visibility_filter() {
  local default_choice="$1" answer compact
  echo ""
  echo "Select which OMERO objects are included in the RDF mapping:"
  echo "  public-data  = OMERO group named 'public-data' (default for new instances)"
  echo "  Demo,room_training = multiple group names are possible (use comma to separate)"
  echo "  system       = or another group name from 'omero group list'"
  echo "  child=1      = groups containing OMERO user ID 1"
  echo "  child>=0     = broad membership selection (may expose private data)"
  echo "  Use child=NUMBER for a user ID"
  read -r -p "Visibility filter [$default_choice]: " answer
  answer="${answer:-$default_choice}"
  compact=$(printf '%s' "$answer" | tr -d '[:space:]')

  PUBLIC_GROUP=""
  PUBLIC_FILTER_MODE=""
  PUBLICCOND=""

  if [[ "$compact" =~ ^child(\>\=|\<\=|\<\>|\!\=|\=|\>|\<)[0-9]+$ ]]; then
    PUBLIC_FILTER_MODE="user"
    PUBLICCOND="${compact#child}"
    FILTER_DISPLAY="child$PUBLICCOND (user-membership filter)"
  elif [[ "$compact" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*(,[a-zA-Z0-9][a-zA-Z0-9_.-]*)*$ ]] \
       && [[ ! "$compact" =~ (^|,)[0-9]+(,|$) ]]; then
    PUBLIC_FILTER_MODE="group"
    PUBLIC_GROUP="$compact"
    FILTER_DISPLAY="$PUBLIC_GROUP (group-name filter)"
  else
    echo "ERROR: Invalid or ambiguous filter '$answer'." >&2
    echo "Use group names (e.g. public-data or Demo,room_training), child=1, or child>=0." >&2
    exit 1
  fi

  if [[ "$PUBLIC_FILTER_MODE" != "user" ]]; then
    PUBLICCOND=">=0"  # Temporary: Cookiecutter must render the source template.
  fi
  if [[ "$PUBLIC_FILTER_MODE" == "user" && "$PUBLICCOND" == ">=0" ]]; then
    echo "WARNING: child>=0 includes every group with a nonnegative user membership."
    echo "         It does NOT enforce public permissions and may expose private metadata."
  fi
}

# Use the freshly generated Cookiecutter, never edit source template.
apply_visibility_filter() {
  local src_obda="$1" src_env="$2"
  "$PYTHON_BIN" - "$src_obda" "$src_env" "$PUBLIC_FILTER_MODE" \
    "$PUBLIC_GROUP" "$PUBLICCOND" <<'PYTHON'
import re
import sys
from pathlib import Path

obda_path, env_path = map(Path, sys.argv[1:3])
mode, group, cond = sys.argv[3:6]
obda = obda_path.read_text(encoding="utf-8")

if mode == "group":
    pattern = re.compile(
        r"\bgroup_id\s+in\s*\(\s*select\s+parent\s+as\s+group_id"
        r"\s+from\s+groupexperimentermap\s+where\s+child\s*"
        r"(?:>=|<=|<>|!=|=|>|<)\s*\d+\s*\)",
        flags=re.IGNORECASE,
    )
    # Preserve the single-group SQL; use IN for comma-separated groups.
    names = group.split(",")
    group_filter = (f"name = '{names[0]}'" if len(names) == 1
                    else "name in (" + ", ".join(f"'{name}'" for name in names) + ")")
    replacement = (
        "group_id in (select id as group_id from experimentergroup "
        f"where {group_filter})"
    )
    obda, count = pattern.subn(replacement, obda)
    if count == 0 or re.search(r"groupexperimentermap\s+where\s+child", obda, re.I):
        raise SystemExit("ERROR: Membership patterns not found or not fully replaced")
    print(f"Replaced {count} membership filters in freshly generated OBDA")
else:
    expected = f"where child{cond}"
    count = obda.count(expected)
    if count == 0:
        raise SystemExit(f"ERROR: Generated OBDA does not include {expected!r}")
    print(f"Rendered {count} conditions with {expected!r}")

# Persist the actual visibility choice. Never insert an obsolete temporary
# PUBLICCOND into the saved .env for group filtering.
env = env_path.read_text(encoding="utf-8")
# Remove legacy PUBLIC_GROUP_ID too when refreshing an older deployment.
for key in ("PUBLIC_FILTER_MODE", "PUBLIC_GROUP", "PUBLIC_GROUP_ID"):
    env = re.sub(rf"(?m)^{key}=.*\n?", "", env)
if mode != "user":
    env = re.sub(r'(?m)^PUBLICCOND=.*$', 'PUBLICCOND=""', env)
env = env.rstrip() + (
    f'\nPUBLIC_FILTER_MODE="{mode}"'
    f'\nPUBLIC_GROUP="{group}"\n'
)
# Validate the generated settings prior to writing either file.
if not re.search(r'(?m)^PUBLICCOND=', env):
    raise SystemExit("ERROR: Generated deploy.env is missing PUBLICCOND")
obda_path.write_text(obda, encoding="utf-8")
env_path.write_text(env, encoding="utf-8")
PYTHON
}

# Read a simple key="value" without executing the deployment's .env file.
read_env_value() {
  local filename="$1" setting="$2"
  [[ -f "$filename" ]] || return 0
  sed -n -E "s/^${setting}=\"([^\"]*)\"$/\1/p" "$filename" | head -n 1
}

###############################################################################
# Optional: update OBDA mapping in an existing deployment
###############################################################################

echo "🔧 Ontop deployment helper"

while true; do
  read -r -p "Do you want to update the OBDA mapping of an existing deployment? [no]/yes: " UPDATE_OBDA
  UPDATE_OBDA=${UPDATE_OBDA:-no}
  UPDATE_OBDA_LC=$(echo "$UPDATE_OBDA" | tr '[:upper:]' '[:lower:]')

  case "$UPDATE_OBDA_LC" in
    yes|y)
      read -r -p "Existing deployment prefix/folder name: " DEPLOY_DIR
      DEPLOY_DIR="${DEPLOY_DIR%/}"

      if [[ -z "$DEPLOY_DIR" ]]; then
        echo "ERROR: Deployment folder cannot be empty." >&2
        exit 1
      fi

      if [[ ! -d "$DEPLOY_DIR" ]]; then
        echo "ERROR: Deployment folder '$DEPLOY_DIR' does not exist." >&2
        exit 1
      fi

      PREFIX="$(basename "$DEPLOY_DIR")"
      DEST_OBDA="${DEPLOY_DIR}/${PREFIX}.obda"

      if [[ ! -f "$DEST_OBDA" ]]; then
        echo "ERROR: Cannot find deployed OBDA file: $DEST_OBDA" >&2
        exit 1
      fi

      SITE_URI=$(grep -E "^${PREFIX}:[[:space:]]+" "$DEST_OBDA" | head -n 1 | awk '{print $2}')
      if [[ -z "${SITE_URI:-}" ]]; then
        echo " ERROR: Could not extract site_uri from $DEST_OBDA" >&2
        echo "   Expected a prefix line like:" >&2
        echo "   ${PREFIX}:   https://example.org/site/" >&2
        exit 1
      fi

      SITE=$(echo "$SITE_URI" | sed -e 's/[\/,#]$//')

      # Default to the saved filter, so pressing Enter preserves it.
      # Old deployments without PUBLIC_FILTER_MODE retain their old child value.
      DEST_ENV="${DEPLOY_DIR}/deploy.env"
      SAVED_MODE=$(read_env_value "$DEST_ENV" PUBLIC_FILTER_MODE)
      SAVED_GROUP=$(read_env_value "$DEST_ENV" PUBLIC_GROUP)
      SAVED_COND=$(read_env_value "$DEST_ENV" PUBLICCOND)
      case "$SAVED_MODE" in
        group)
          FILTER_DEFAULT="${SAVED_GROUP:-public-data}" ;;
        group_id)
          echo "ERROR: This deployment uses the retired group-id option." >&2
          echo "       Select a group name with the previous script before updating." >&2
          exit 1 ;;
        user)
          FILTER_DEFAULT="child${SAVED_COND}" ;;
        *)
          # Legacy config, or first update of an older OBDA deployment.
          FILTER_DEFAULT=""
          if [[ -n "$SAVED_COND" ]]; then
            FILTER_DEFAULT="child${SAVED_COND}"
          else
            OLD_COND=$(grep -Eo 'where child[[:space:]]*([=<>!]+)[[:space:]]*[0-9]+' "$DEST_OBDA" \
              | head -n 1 | sed -E 's/.*child[[:space:]]*//; s/[[:space:]]//g' || true)
            if [[ -n "$OLD_COND" ]]; then
              FILTER_DEFAULT="child${OLD_COND}"
            fi
          fi
          if [[ -z "$FILTER_DEFAULT" ]]; then
            echo "ERROR: Unable to determine previous visibility filter." >&2
            echo "Specify PUBLIC_FILTER_MODE and related values in deploy.env." >&2
            exit 1
          fi
          ;;
      esac
      choose_visibility_filter "$FILTER_DEFAULT"

      echo ""
      echo "The update will use these detected values:"
      echo "   deployment : $DEPLOY_DIR"
      echo "   prefix     : $PREFIX"
      echo "   site_uri   : $SITE_URI"
      echo "   visibility : $FILTER_DISPLAY"
      echo ""

      while true; do
        read -r -p "Continue with OBDA update? [yes]/no: " CONFIRM_UPDATE
        CONFIRM_UPDATE=${CONFIRM_UPDATE:-yes}
        CONFIRM_UPDATE_LC=$(echo "$CONFIRM_UPDATE" | tr '[:upper:]' '[:lower:]')

        case "$CONFIRM_UPDATE_LC" in
          yes|y)
            break
            ;;
          no|n)
            echo "Update cancelled."
            exit 0
            ;;
          *)
            echo "Please answer 'yes' or 'no' (or press Enter for 'yes')."
            ;;
        esac
      done

      echo ""
      echo " Preparing OBDA template from latest repository mapping ..."

      if [[ -f "prepare_obda_template.py" ]]; then
        if command -v "$PYTHON_BIN" >/dev/null 2>&1; then
          "$PYTHON_BIN" prepare_obda_template.py
        else
          echo " ERROR: Python interpreter '$PYTHON_BIN' not found."
          exit 1
        fi
      else
        echo " ERROR: prepare_obda_template.py not found."
        exit 1
      fi

      CC_ARGS=(
        "templates"
        -o "$OUT"
        --no-input
        deploy_name="$SETTINGS"
        jdbc_user="dummy"
        jdbc_password="dummy"
        db_host="localhost"
        prefix="$PREFIX"
        site_uri="$SITE_URI"
        site="$SITE"
        publiccond="$PUBLICCOND"
      )

      echo ""
      echo "  Regenerating OBDA with Cookiecutter ..."
      cookiecutter "${CC_ARGS[@]}"

      GEN_DIR=""
      for d in "$OUT"/*; do
        if [[ -d "$d" ]]; then
          GEN_DIR="$d"
          break
        fi
      done

      if [[ -z "$GEN_DIR" ]]; then
        echo " ERROR: No generated directory found in '$OUT'" >&2
        exit 1
      fi

      SRC_OBDA="$GEN_DIR/omero-ontop-mappings.obda"
      SRC_ENV="$GEN_DIR/deploy.env"

      if [[ ! -f "$SRC_OBDA" || ! -f "$SRC_ENV" ]]; then
        echo "ERROR: Generated OBDA or deploy.env not found in $GEN_DIR" >&2
        exit 1
      fi
      apply_visibility_filter "$SRC_OBDA" "$SRC_ENV"
      echo "NOTE: Full mapping regenerated from latest template."    

      #########################################################################
      # Update OBDA mapping
      #########################################################################

      BACKUP_STAMP=$(date +%Y%m%d-%H%M%S)
      BACKUP_OBDA="${DEST_OBDA}.backup.${BACKUP_STAMP}"
      cp -v "$DEST_OBDA" "$BACKUP_OBDA"
      cp -v "$SRC_OBDA" "$DEST_OBDA"

      # Keep the existing deployment record synchronized with the OBDA mapping.
      DEST_ENV="${DEPLOY_DIR}/deploy.env"
      if [[ -f "$DEST_ENV" ]]; then
        cp -v "$DEST_ENV" "${DEST_ENV}.backup.${BACKUP_STAMP}"
      fi
      cp -v "$SRC_ENV" "$DEST_ENV"

      echo ""
      echo " Existing deployment OBDA and deploy.env updated:"
      echo "   $DEST_OBDA"
      echo "   $DEST_ENV"
      echo ""
      echo "OBDA backup created:"
      echo "   $BACKUP_OBDA"

      #########################################################################
      # Optionally update ontology (.ttl)
      #########################################################################

      SRC_TTL="${BASE_DIR}/omero-ontop-mappings.ttl"
      DEST_TTL="${DEPLOY_DIR}/${PREFIX}.ttl"

      if [[ -f "$SRC_TTL" && -f "$DEST_TTL" ]]; then

        while true; do
          read -r -p "Also update ontology file (.ttl)? [yes]/no: " UPDATE_TTL
          UPDATE_TTL=${UPDATE_TTL:-yes}
          UPDATE_TTL_LC=$(echo "$UPDATE_TTL" | tr '[:upper:]' '[:lower:]')

          case "$UPDATE_TTL_LC" in
            yes|y)
              BACKUP_TTL="${DEST_TTL}.backup.$(date +%Y%m%d-%H%M%S)"
              cp -v "$DEST_TTL" "$BACKUP_TTL"
              cp -v "$SRC_TTL" "$DEST_TTL"

              echo ""
              echo " Existing deployment ontology updated:"
              echo "   $DEST_TTL"
              echo ""
              echo "Backup created:"
              echo "   $BACKUP_TTL"
              break
              ;;

            no|n)
              echo "Skipping ontology update."
              break
              ;;

            *)
              echo "Please answer 'yes' or 'no' (or press Enter for 'yes')."
              ;;
          esac
        done

      else
        echo ""
        echo " Ontology update skipped."
        echo "   Source or destination ontology file not found."
      fi

      echo ""
      echo "Next steps:"
      echo "  cd $DEPLOY_DIR"
      echo "  ./${PREFIX}-ontop-materialize.sh"
      echo ""
      echo "If using QLever, reindex after materializing."
      exit 0
      ;;
    no|n)
      break
      ;;
    *)
      echo "Please answer 'yes' or 'no' (or press Enter for 'no')."
      ;;
  esac
done

echo " Ontop deployment configuration"

# --- Ask user for values
echo "Please enter database username (postgres user), password, and its URL, e.g.: localhost or host.example.com"
read -r -p "Postgres user: " JDBC_USER
while [[ -z "$JDBC_USER" ]]; do
  echo "user cannot be empty."
  read -r -p "Postgres user: " JDBC_USER
done

read -r -s -p "DB password: " JDBC_PASS
echo
while [[ -z "$JDBC_PASS" ]]; do
  echo "DB password cannot be empty."
  read -r -s -p "DB password: " JDBC_PASS
  echo
done

read -r -p "DB host [localhost]: " DB_HOST
DB_HOST=${DB_HOST:-localhost}
echo ""
echo "Enter PREFIX: RDF prefix for site instance, e.g. \"iob\"."
read -r -p "prefix [ex]: " PREFIX
PREFIX=${PREFIX:-ex}
echo "Enter URI: URI of site instance including trailing slash or #, e.g. \"https://institute.of.bioimaging.com/\"."
read -r -p "site_uri [https://example.org/]: " SITE_URI
SITE_URI=${SITE_URI:-https://example.org/}
SITE=$(echo "$SITE_URI" | sed -e 's/[\/,#]$//')
echo ""
# For new deployments, favor a named group over broad membership.
# User can explicitly select child=1 or child>=0 instead.
choose_visibility_filter "public-data"

###############################################################################
# QLever SPARQL endpoint questions (both asked here, before Cookiecutter)
###############################################################################

CREATE_QLEVER_ENDPOINT="no"
INSTALL_QLEVER="no"

echo ""
echo "QLever SPARQL endpoint setup:"
while true; do
  read -r -p "Do you want to create a QLever SPARQL endpoint serving the materialized RDF? [no]/yes: " ENABLE_QLEVER
  ENABLE_QLEVER=${ENABLE_QLEVER:-no}
  ENABLE_QLEVER_LC=$(echo "$ENABLE_QLEVER" | tr '[:upper:]' '[:lower:]')

  case "$ENABLE_QLEVER_LC" in
    yes|y)
      CREATE_QLEVER_ENDPOINT="yes"
      break
      ;;
    no|n)
      CREATE_QLEVER_ENDPOINT="no"
      break
      ;;
    *)
      echo "Please answer 'yes' or 'no' (or press Enter for 'no')."
      ;;
  esac
done

if [[ "$CREATE_QLEVER_ENDPOINT" == "yes" ]]; then
  QLEVER_DIR_PREVIEW="${PREFIX}/qlever"
  while true; do
    read -r -p "Do you want to install QLever? [no]/yes: " INSTALL_QLEVER_ANSWER
    INSTALL_QLEVER_ANSWER=${INSTALL_QLEVER_ANSWER:-no}
    INSTALL_QLEVER_LC=$(echo "$INSTALL_QLEVER_ANSWER" | tr '[:upper:]' '[:lower:]')

    case "$INSTALL_QLEVER_LC" in
      yes|y)
        INSTALL_QLEVER="yes"
        break
        ;;
      no|n)
        INSTALL_QLEVER="no"
        break
        ;;
      *)
        echo "Please answer 'yes' or 'no' (or press Enter for 'no')."
        ;;
    esac
  done
fi
## Use most recent mapping file to create template for cookiecutter
echo ""
echo "🔄 Preparing OBDA template for Cookiecutter ..."

if [[ -f "prepare_obda_template.py" ]]; then
  if command -v "$PYTHON_BIN" >/dev/null 2>&1; then
    "$PYTHON_BIN" prepare_obda_template.py
  else
    echo "❌ ERROR: Python interpreter '$PYTHON_BIN' not found."
    echo "   Set PYTHON_BIN before running this script, e.g.:"
    echo "   PYTHON_BIN=python3 ./deployment_cookiecutter.sh"
    exit 1
  fi
else
  echo "⚠️ WARNING: prepare_obda_template.py not found — OBDA template not updated."
fi

# 2) Build cookiecutter args
CC_ARGS=(
  "templates"
  -o "$OUT"
  --no-input
  deploy_name="$SETTINGS"
  jdbc_user="$JDBC_USER"
  jdbc_password="$JDBC_PASS"
  db_host="$DB_HOST"
  prefix="$PREFIX"
  site_uri="$SITE_URI"
  site="$SITE"
  publiccond="$PUBLICCOND"
)
echo ""
echo "⚙️  Running Cookiecutter ..."
cookiecutter "${CC_ARGS[@]}"

# 3) Find the generated project directory inside $OUT
GEN_DIR=""
for d in "$OUT"/*; do
  if [[ -d "$d" ]]; then
    GEN_DIR="$d"
    break
  fi
done

if [[ -z "$GEN_DIR" ]]; then
  echo "❌ ERROR: No generated directory found in '$OUT'" >&2
  exit 1
fi

SRC_PROP="$GEN_DIR/omero-ontop-mappings.properties"
SRC_OBDA="$GEN_DIR/omero-ontop-mappings.obda"
SRC_ENV="$GEN_DIR/deploy.env"

if [[ ! -f "$SRC_PROP" ]]; then
  echo "❌ ERROR: Generated properties file not found at $SRC_PROP" >&2
  exit 1
fi

if [[ ! -f "$SRC_OBDA" ]]; then
  echo "❌ ERROR: Generated OBDA file not found at $SRC_OBDA" >&2
  exit 1
fi

if [[ ! -f "$SRC_ENV" ]]; then
  echo "❌ ERROR: deploy.env not found at $SRC_ENV" >&2
  exit 1
fi

# Apply the requested visibility filter to the freshly generated new deployment.
apply_visibility_filter "$SRC_OBDA" "$SRC_ENV"

# 4) Load generated deployment settings.
. "$SRC_ENV"

if [[ -z "$PREFIX" ]]; then
  echo "❌ ERROR: PREFIX is empty after sourcing deploy.env" >&2
  exit 1
fi

echo "📁 Creating deployment folder '$PREFIX'..."
mkdir -p "$PREFIX"

###############################################################################
# QLever folder + optional venv-local install
###############################################################################
if [[ "$CREATE_QLEVER_ENDPOINT" == "yes" ]]; then
  QLEVER_DIR="${PREFIX}/qlever"
  INSTALL_LOG="$QLEVER_DIR/qlever_install.log"

  echo "📁 Creating QLever subdirectory: $QLEVER_DIR"
  mkdir -p "$QLEVER_DIR"

  if [[ "$INSTALL_QLEVER" == "yes" ]]; then
    echo "⬇️ Installing QLever into current virtual environment."
    if command -v "$PYTHON_BIN" >/dev/null 2>&1; then
      if "$PYTHON_BIN" -m pip install qlever --quiet >"$INSTALL_LOG" 2>&1; then ## use quiet flag. Report only if error occurs
        echo "   QLever installed successfully. (Details in $INSTALL_LOG)"
      else
        echo "⚠️ QLever installation failed. Showing log:"
        echo "------------------------------------------------------------"
        cat "$INSTALL_LOG"
        echo "------------------------------------------------------------"
      fi
    else
      echo "⚠️ '${PYTHON_BIN}' command not found. Please ensure your virtual environment is activated"
      echo "   or set PYTHON_BIN to the correct interpreter before running this script."
    fi
  else
    echo "Skipping QLever installation. Directory '$QLEVER_DIR' is ready for manual setup."
  fi
fi

# 5) Copy / rename files into deployment folder

# Properties from Cookiecutter (already escaped & chmodded by hook)
install -m 600 "$SRC_PROP" "${PREFIX}/${PREFIX}.properties"

# TTL from base dir, renamed
if [[ -f "$BASE_DIR/omero-ontop-mappings.ttl" ]]; then
  cp -v "$BASE_DIR/omero-ontop-mappings.ttl" "${PREFIX}/${PREFIX}.ttl"
fi

# Catalog + portal
if [[ -f "$BASE_DIR/catalog-v001.xml" ]]; then
  cp -v "$BASE_DIR/catalog-v001.xml" "${PREFIX}/."
fi

if [[ -f "$BASE_DIR/portal.toml" ]]; then
  cp -v "$BASE_DIR/portal.toml" "${PREFIX}/."
fi

# OBDA from Cookiecutter, renamed
cp -v "$SRC_OBDA" "${PREFIX}/${PREFIX}.obda"

# Deployment values, useful for future update operations
cp -v "$SRC_ENV" "${PREFIX}/deploy.env"

# Ontop launch script
if [[ -f "$BASE_DIR/omero-ontop.sh" ]]; then
  sed "s/omero-ontop-mappings/${PREFIX}/g" "$BASE_DIR/omero-ontop.sh" > "${PREFIX}/${PREFIX}-ontop-endpoint.sh"
  chmod +x "${PREFIX}/${PREFIX}-ontop-endpoint.sh"
fi

# 6) Print confirmation (no password)
DEST_PROP="${PREFIX}/${PREFIX}.properties"

jdbc_user_final=$(grep -E '^jdbc\.user=' "$DEST_PROP" | sed 's/^jdbc\.user=//')
jdbc_url=$(grep -E '^jdbc\.url=' "$DEST_PROP" | sed 's/^jdbc\.url=//; s/\\:/:/g')
db_host_final=$(echo "$jdbc_url" | sed 's#^jdbc:postgresql://##; s/:5432.*$//')


echo ""
echo " Deployment folder created: $PREFIX/"

echo ""
echo "   Postgres user : $jdbc_user_final"
echo "   db_host   : $db_host_final"
echo "   jdbc.url  : $jdbc_url"
echo "   prefix    : $PREFIX"
echo "   site_uri  : $SITE_URI"
echo "   visibility: $FILTER_DISPLAY"
if [[ "$CREATE_QLEVER_ENDPOINT" == "yes" ]]; then
  if [[ "$INSTALL_QLEVER" == "yes" ]]; then
    echo "   qlever    : directory '$PREFIX/qlever' created, '${PYTHON_BIN} -m pip install qlever' attempted"
  else
    echo "   qlever    : directory '$PREFIX/qlever' created (QLever not installed by script)"
  fi
fi
echo ""
echo "To start ontop endpoint:"
echo "  cd $PREFIX"
echo "  ./${PREFIX}-ontop-endpoint.sh"
echo ""

################################################################################
# 7) Create materialization script in same directory as deployment folder
################################################################################

MAT_DIR=${PREFIX}
MAT_SCRIPT="${MAT_DIR}/${PREFIX}-ontop-materialize.sh"

cat > "$MAT_SCRIPT" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail

# Materialize VKG

# Directory of this script (materialize/)
SCRIPT_DIR="\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)"
# Project root = parent of materialize/
BASE_DIR="\$(cd "\$SCRIPT_DIR/.." && pwd)"

# Path to ONTOP CLI binary (adjust if needed)
ONTOPBIN="\$BASE_DIR/ontop-cli/ontop"

# Deployment folder name injected by cookiecutter
DEPLOY_DIR="\$BASE_DIR/${PREFIX}"

MAPPING="\$DEPLOY_DIR/${PREFIX}.obda"
ONTOLOGY="\$DEPLOY_DIR/${PREFIX}.ttl"
PROPERTIES="\$DEPLOY_DIR/${PREFIX}.properties"

OUTPUT="\$SCRIPT_DIR/materialized_data.ttl"

date
"\$ONTOPBIN" materialize \\
  --mapping "\$MAPPING" \\
  --ontology "\$ONTOLOGY" \\
  --properties "\$PROPERTIES" \\
  --format turtle \\
  --output "\$OUTPUT"
date
EOF

chmod +x "$MAT_SCRIPT"

echo ""
echo " Materialization script created:"
echo "   $MAT_SCRIPT"
echo ""
###############################################################################
# QLever: Copy qlever scripts
###############################################################################
if [[ "$CREATE_QLEVER_ENDPOINT" == "yes" ]]; then

  QLEVER_SRC="./qlever"
  QLEVER_DST="${PREFIX}/qlever"

  if [[ ! -d "$QLEVER_SRC" ]]; then
    echo "⚠️ WARNING: qLever folder not found at $QLEVER_SRC"
  else
    echo "📁 Copying QLever scripts..."
    mkdir -p "$QLEVER_DST"
    cp -a "$QLEVER_SRC"/. "$QLEVER_DST"/ #portable for Mac and linux. Avoids extra unnecessary subdirectory on ubuntu
    chmod +x "$QLEVER_DST/"*.sh 2>/dev/null || true
  fi

  echo ""
  echo " QLever setup information"
  echo ""
  echo "To use the QLever SPARQL endpoint, follow these steps:"
  echo ""
  echo "1️⃣ Change into the QLever directory:"
  echo "   cd ${PREFIX}/qlever"
  echo ""
  echo "2️⃣ Index the materialized RDF data:"
  echo "   ./reindex_ome_data.sh"
  echo ""
  echo "  This will create the QLever index files inside:"
  echo "    ${PREFIX}/qlever/index_output/"
  echo ""
  echo "3️⃣ Start the QLever server:"
  echo "   ./start_qlever.sh"
  echo ""
  echo "4️⃣ Start the QLever Web UI:"
  echo "   ./launch_qlever-ui-mpiebkg.sh"
  echo ""
fi