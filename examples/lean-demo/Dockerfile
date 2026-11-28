ARG STITCH_BASE
FROM ${STITCH_BASE}
COPY --from=source . /src
RUN cd /src && lake build && chmod -R a+rwX /src /opt/elan
