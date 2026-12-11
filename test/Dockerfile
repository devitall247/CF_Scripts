FROM registry.access.redhat.com/ubi9/ubi:latest
# Mock ColdFusion 2023 layout: a jvm.config like the real one, and a stub control script
RUN mkdir -p /opt/coldfusion2023/cfusion/bin /opt/coldfusion2023/jre/bin && \
    printf '%s\n' \
      '#' \
      '# VM configuration' \
      '#' \
      'java.home=/opt/coldfusion2023/jre' \
      '' \
      '# Arguments to VM' \
      'java.args=-server -Xms256m -Xmx1024m --add-opens=java.base/java.lang=ALL-UNNAMED' \
      'java.library.path={application.home}/lib' \
      > /opt/coldfusion2023/cfusion/bin/jvm.config && \
    printf '#!/bin/bash\necho "[mock coldfusion] $1 OK"\n' > /opt/coldfusion2023/cfusion/bin/coldfusion && \
    chmod +x /opt/coldfusion2023/cfusion/bin/coldfusion
COPY cf2023-update-java.sh /root/
WORKDIR /root
CMD ["/bin/bash"]
