# The ERP release image (VC-891): the bench, the pinned apps and their built assets, so a new
# release starts next to the live one instead of being rebuilt on the server.
#
# Build it with .github/scripts/build-release-image.sh, which supplies every ARG below from the
# files that already hold them (docker-compose.yml, init.sh). There are no defaults on purpose: a
# plain `docker build` fails instead of building unpinned versions.
#
# The image is public knowledge: no secret, no .env and no site belongs in it. Settings and the
# site folder arrive when a container starts.
ARG BENCH_IMAGE
FROM ${BENCH_IMAGE}

ENV PATH=${NVM_DIR}/versions/node/v${NODE_VERSION_DEVELOP}/bin/:${PATH}

COPY install-aws-cli.sh /tmp/install-aws-cli.sh
RUN bash /tmp/install-aws-cli.sh && aws --version

ARG FRAPPE_REF
ARG ERPNEXT_REF
ARG HRMS_REF
ARG SAH_CRM_REPO
ARG SAH_CRM_BRANCH
ARG SAH_CRM_SHA

# One layer, so nothing an app's install step deletes stays in the image. Full URLs: for a bare
# name, bench asks the GitHub API, which rate-limits shared runners. Assets are built once, after
# every app is in place. The clone follows a branch, so the commit is checked against the one the
# build was asked for.
RUN set -eu; \
    : "${FRAPPE_REF:?}" "${ERPNEXT_REF:?}" "${HRMS_REF:?}" "${SAH_CRM_REPO:?}" "${SAH_CRM_BRANCH:?}" "${SAH_CRM_SHA:?}"; \
    cd /home/frappe; \
    bench init --skip-assets --no-procfile --no-backups --skip-redis-config-generation --frappe-branch "$FRAPPE_REF" frappe-bench < /dev/null; \
    cd frappe-bench; \
    bench get-app --skip-assets --branch "$ERPNEXT_REF" https://github.com/frappe/erpnext < /dev/null; \
    bench get-app --skip-assets --branch "$HRMS_REF" https://github.com/frappe/hrms < /dev/null; \
    bench get-app --skip-assets --branch "$SAH_CRM_BRANCH" "$SAH_CRM_REPO" < /dev/null; \
    test "$(git -C apps/sah_crm rev-parse HEAD)" = "$SAH_CRM_SHA"; \
    bench build; \
    test -s sites/assets/assets.json; \
    rm -rf /home/frappe/.cache

COPY bucket-env.sh push-to-bucket.sh /home/frappe/
COPY configure_2fa.py configure_mcp.py configure_microsoft_login.py slot.sh slot_serve.py slot_task.py release_fingerprint.py /home/frappe/release/

# What a migration of this release would act on. A deploy compares it with the live release's.
RUN python3 /home/frappe/release/release_fingerprint.py /home/frappe/frappe-bench \
        "frappe=$FRAPPE_REF" "erpnext=$ERPNEXT_REF" "hrms=$HRMS_REF" > /home/frappe/release-fingerprint.txt

LABEL com.sahdiagnostics.erp.frappe=${FRAPPE_REF} \
      com.sahdiagnostics.erp.erpnext=${ERPNEXT_REF} \
      com.sahdiagnostics.erp.hrms=${HRMS_REF} \
      com.sahdiagnostics.erp.sah_crm=${SAH_CRM_SHA}

WORKDIR /home/frappe/frappe-bench
