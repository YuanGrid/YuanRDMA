# DOCA Telemetry Service Guide

> - 原始 URL：<https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide>
> - 文档版本：NVIDIA DOCA Documentation v3.6.0（页面标注 Last updated: 2026-11-16）
> - 抓取日期：2026-12-02
> - 说明：NVIDIA 公开网页正文的存档副本（导航、页脚、脚本已去掉；图片只保留原站链接；公式保留 LaTeX 源码）。版权归 NVIDIA Corporation，以官网最新版为准。

This guide provides instructions on how to use the DOCA Telemetry Service (DTS) container on top of hosts or NVIDIA® BlueField® DPU.

## Introduction

DOCA Telemetry Service (DTS) provides real-time system and workload metrics for BlueField platforms and supported host systems from built-in providers and from external telemetry applications.

Release notes are available at the [bottom](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Release-Notes) of the page.

### Data Export Options

DTS supports the following export mechanisms:

- Prometheus Endpoint (pull)
- OpenTelemetry (push)
- Prometheus Remote Write (push)
- Fluent Bit (push)
- Storage

DTS can export telemetry collected by application utilizing the DOCA Telemetry Exporter API library.

DTS can store collected data in binary files located at `/opt/mellanox/doca/services/telemetry/data` directory. By default, data writing is disabled. Binary files can be read using the clx_read binary packaged in collectx-clxapidev linux package.

As DTS may generate a large volume of telemetry, output can be filtered using the `fieldset` or `counterset` options. For more details, see [Counterset and Fieldset files](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Counterset-and-Fieldset-Files).

## Service Deployment

DTS is available as a built-in service on BlueField DPUs and as a container image on NVIDIA NGC for hosts.

Since DTS does not monitor all changes related to firmware, networking, firewall settings, or other system components, it is strongly recommended (and in some cases required) to restart DTS after any server configuration changes to ensure proper operation.

### Built-in DOCA Service Image (BlueField)

DOCA Telemetry Service is included by default in the BlueField DPU image. Each DPU image ships with a fixed version of the service, providing out-of-the-box support for applications using the [DOCA Telemetry Exporter](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-exporter) library.

### DOCA Telemetry Exporter Integration

Applications using the [DOCA Telemetry Exporter](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-exporter) API can leverage DTS Inter-Process Communication (IPC) to export collected telemetry data through DTS.

The export modules available in DTS are also integrated into the DOCA Telemetry Exporter. Both solutions support decoupling telemetry collection from export configuration and allow data to be exported either directly from the library (e.g., to Prometheus or OpenTelemetry) or indirectly via DTS using IPC.

[Image: image-2025-7-3_17-10-52.png](https://networking-docs.nvidia.com/doca/__attachments/a_bfecf5310d49bf9ba8137dd7b07b558f532e0ecacbe7076390740da52269e6ed/image-2025-7-3_17-10-52.png?cb=4a5edd2fba451924a4d47733821f796b)

### DOCA Service on NGC

In addition to the built-in image, updated DTS versions are available on [NVIDIA NGC](https://catalog.ngc.nvidia.com/orgs/nvidia/teams/doca/containers/doca_telemetry). This is useful for hosts, or for BlueField if you need to upgrade to a newer version than the one bundled with the BlueField OS. Refer to the container's [NGC page](https://catalog.ngc.nvidia.com/orgs/nvidia/teams/doca/containers/doca_telemetry) for service-specific configuration and deployment steps.

For more information about the deployment of DOCA containers on top of the BlueField DPU, refer to [*NVIDIA DOCA Container Deployment Guide*](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-container-deployment-guide).

### DPU Deployment

On BlueField DPUs, DTS starts automatically during boot using the configuration defined in:

```
/etc/kubelet.d/doca_telemetry_standalone.yaml
```

- To disable auto-start, remove the YAML file from this path
- Changes to the YAML file are applied on system restart

DTS file location: `/opt/mellanox/doca/services/telemetry/`

- Container volume mounts:
    - `config/`
    - `data/`
    - `ipc_sockets/`
- Backup artifacts:
    - `doca_telemetry_service_${version}_arm64.tar.gz` – DTS container image
    - `doca_telemetry_standalone.yaml` – backup of the default boot YAML

### Host Deployment

DTS supports deployment on `x86_64` and `aarch64` host architectures. All exporters and providers run from a single Docker container.

1. Initialize and configure host DTS with the desired DTS version:

    ```
    export DTS_IMAGE="nvcr.io/nvidia/doca/doca_telemetry:<desired-DTS-host-version>"
    docker run -v "/opt/mellanox/doca/services/telemetry/config:/config" --rm --name doca-telemetry-init -it $DTS_IMAGE /bin/bash -c "DTS_CONFIG_DIR=host /usr/bin/telemetry-init.sh"
    ```

2. Launch the DTS container:

    ```
    docker run -d --net=host --uts=host --ipc=host --pid=host --privileged --gpus all \
               -v "/opt/mellanox/doca/services/telemetry/config:/config" \
               -v "/opt/mellanox/doca/services/telemetry/ipc_sockets:/tmp/ipc_sockets" \
               -v "/opt/mellanox/doca/services/telemetry/data:/data" \
               -v "/opt/mellanox/doca/services/telemetry/log:/var/log" \
               --rm --name doca-telemetry -it $DTS_IMAGE /usr/bin/telemetry-run.sh
    ```

### Deploying with Grafana Monitoring

This chapter provides an overview and deployment configuration of DOCA Telemetry Service with [Grafana](https://grafana.com/).

#### Grafana Deployment Prerequisites

- BlueField DPU running DOCA Telemetry Service.
- Optional remote server to host Grafana and Prometheus.
- Prometheus installed on the host machine. Please refer to the [Prometheus website](https://prometheus.io/) for more information.
- Grafana installed on the host machine. Please refer to [Grafana Labs website](https://grafana.com/)for more information.

#### Grafana Deployment Configuration

[Image: configuration-diagram.png](https://networking-docs.nvidia.com/doca/__attachments/a_6213cb6555882cf92b56af207158acf043c4eaea93570207c68d86464b00b4be/configuration-diagram.png?cb=a472aed4e7439fc8fa7eefc73ffaa942)

##### DTS Configuration (DPU Side)

Configuring DTS to export the sysfs counter using the Prometheus plugin:

Sysfs is used as an example, other counters are available.

1. Make sure the sysfs counter is enabled.

    ```
    vim /opt/mellanox/doca/services/telemetry/config/dts_config.ini

    enable-provider=sysfs
    ```

2. Enable Prometheus exporter by setting the `prometheus` address and port.

    ```
    vim /opt/mellanox/doca/services/telemetry/config/dts_config.ini

    prometheus=http://0.0.0.0:9100
    ```

DTS must be restarted to apply changes.

##### Prometheus Configuration (Remote Server)

Please download Prometheus for your platform.

Prometheus is configured via command-line flags and a configuration file, `prometheus.yml`.

1. Open the `prometheus.yml` file and configure the DPU as the endpoint target.

    ```
    vim prometheus.yml
    # metrics_path defaults to '/metrics'
    # scheme defaults to 'http'.

    static_configs:
    - targets: ["<dpu-ip>:<prometheus-port>"]
    ```

    Where:
    - `<dpu-ip>` is the DPU IP address. Prometheus reaches to this IP to pull data.
    - `<prometheus-port>` the exporter port that set in [DTS configuration](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-DTS-Configuration-(DPU-Side%29).

2. Run Prometheus server:

    ```
    ./prometheus --config.file="prometheus.yml"
    ```

##### Grafana Configuration (Remote Server)

Please download and install Grafana for your platform.

1. Setup Grafana. Please refer to [Install Grafana](https://grafana.com/docs/grafana/latest/setup-grafana/installation/) guide in Grafana documentation.

2. Log into the Grafana dashboard at `http://localhost:3000`.

3. Add Prometheus as data source by navigating to Settings → Data sources → Add data source → Prometheus.

4. Configure the Prometheus data source. Under the HTTP section, set the Prometheus server address.

    [Image: url_address.png](https://networking-docs.nvidia.com/doca/__attachments/a_ed3e324087cb570747d1577cfcfb351a1cadfad4070fe8a8ef63e5a000c9fa41/url_address.png?cb=ed72f35708b7c7e43c6a85d5b21ae39d)

5. Save and test.

#### Exploring Telemetry Data

Go to the Explore page on the left-hand side and choose a Prometheus provider.

Choose a metric to display and specify a label. The label can be used to filter out data based on the source and HCA devices.

[Image: explore.png](https://networking-docs.nvidia.com/doca/__attachments/a_9871565c5352211a65fe2d52765fa658c75fc11086aff736cbc6f4a76e700dd5/explore.png?cb=0e47bf30ee457e0979cc61ae4672bf80)

Graph display after selecting a metric and specifying a label to filter by:

[Image: grapgh.png](https://networking-docs.nvidia.com/doca/__attachments/a_1553e76c11bfdbac9563e410de2baf2240376073057dd1362b2df8a934890cca/grapgh.png?cb=58d3e78e8698b698391642fd3f5f770a)

## DTS Configuration

DTS configuration is located at `/opt/mellanox/doca/services/telemetry/config`.

This directory is initialized during service startup. It contains the main configuration file (`dts_config.ini`) and a folder for Fluent Bit configuration (`fluent_bit_configs`). The `dts_config.ini` file is used to control telemetry provider behavior, exporter settings, sampling rates, and data output. Fluent Bit integration is discussed separately in the [Fluent Bit](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Fluent-Bit) section.

Any changes to `dts_config.ini` automatically trigger a DTS restart within 60 seconds to apply updates.

### Initialization Scripts (BlueField Deployment)

The DTS container’s `initContainers` section of the `.yaml` file executes two initialization scripts:

- `/usr/bin/telemetry-init.sh` – Generates default configuration files only if the `config` directory is empty
- `/usr/bin/enable-fluent-forward.sh` – Configures the Fluent Bit forwarding destination (host and port). This script only runs when both parameters are provided and will overwrite the `fluent_bit_configs` directory with a new `.exp` configuration file.

### Enabling Fluent Bit Forwarding

To enable Fluent Bit forwarding, add the destination IP and port to the command line in the `initContainers` section of your deployment YAML:

```
command: ["/bin/bash", "-c", "/usr/bin/telemetry-init.sh && /usr/bin/enable-fluent-forward.sh -i=127.0.0.1 -p=24224"]
```

The IP and port shown above are examples. See the "[Fluent Bit](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Fluent-Bit)" section for manual configuration guidance.

### Generating Configuration

The `config` directory starts empty by default. The initialization process will generate default configuration files during first launch.

### Resetting Configuration

To reset DTS to its default state:

1. Delete all files from `/opt/mellanox/doca/services/telemetry/config/`.
2. Restart the DTS container to regenerate default configuration files.

### Sampling Interval

The sampling interval for most telemetry providers is controlled by the `update` parameter in `dts_config.ini`:

```
# Sampling interval for providers (milliseconds)
update=1000
```

Export frequency may differ due to internal buffer logic. Data is exported once a page of counters is filled. You can enforce a time-based flush using the `sync-time-limit` parameter:

```
# Timeout for forced page rotation in seconds
sync-time-limit=10000
```

### Open-File Limit

Dense deployments with many devices or providers may require more file descriptors than the inherited container default. Use `nofile-limit` to request a process soft open-file limit when DTS starts:

```
nofile-limit=8192
```

The standard DTS profile requests `8192`. DTS cannot raise its soft limit above the container's hard limit, so the requested value is capped at that limit. If the soft limit cannot be raised, DTS logs a warning and continues with the inherited value. Set `nofile-limit=0` to leave the inherited limit unchanged.

### Enabling Providers

To enable a telemetry provider, uncomment its `enable-provider` line in `dts_config.ini`. For example:

```
enable-provider=ethtool
```

See the "[Providers](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Telemetry-Providers)" section for a full list of available telemetry providers.

#### Remote Collection (BlueField Only)

Some providers may not function correctly within a container and require remote execution. Enable this mode as follows:

1. Start the [DOCA privileged executor](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-DOCA-Privileged-Executor) (DPE):

    ```
    systemctl start dpe
    ```

2. Prefix the provider name with `grpc.`. For example, the following line configures remote collection of the `sysfs.fw_pages` component:

    ```
    enable-provider=grpc.sysfs.fw_pages
    ```

3. For provider-specific configuration, apply the same prefix. Building upon the previous example:

    ```
    grpc.sysfs.fw_pages.mlx5_1=ignore
    ```

### Syslog Integration

DTS default is logging to clx.log files under the log folder. DTS can additionally forward logs to the host's syslog (via systemd-journald) by enabling dual logging:

```
syslog-and-stream=true
```

With this enabled, log messages are written to both the clx.log file and the host journal.

#### Requirements

- The host must have journalctl available and a systemd-journald socket at `/run/systemd/journal/dev-log`.
- The DTS container must mount the host's journal socket, e.g. for `docker run` mount:  
    `-v /run/systemd/journal/dev-log:/dev/log`

#### Verifying syslog entries

`journalctl _COMM=clx _TRANSPORT=syslog --no-pager -o cat`

#### Forwarding to a central log aggregator

Syslog entries can be forwarded off-host using rsyslog with the imjournal module (journald owns /dev/log, so rsyslog reads via the journal rather than listening on the socket directly).

Filter on `programname == "clx"` and forward using a standard syslog template (e.g. `RSYSLOG_SyslogProtocol23Format` for RFC5424).

### Enabling Data Output

To enable writing collected data to disk, uncomment the following line in `dts_config.ini`:

```
output=/data
```

### Enabling IPC with External Applications

To enable inter-process communication (IPC) between DTS and a non-containerized application, refer to the section "Using IPC with Non-container Application" in [*DOCA Telemetry Exporter*](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-exporter).

IPC requires write access to the DTS socket.

For applications streaming over IPC, DTS converts the application's `source_id` to `app_source_id`, and assigns the host identity as `source_id`. This is required from a cluster perspective, to correlate the application with the host it runs on. To disable this behavior, set `ipc-source-id-override-sources=` (empty) in the DTS config to turn off the hostname override for all sources, or list specific application source IDs (comma-separated, exact match) to override only those.

### Level Labels

DTS supports metadata static labels for telemetry exporters such as Prometheus and OpenTelemetry. Labels can be configured globally or per device, and are defined in `/opt/mellanox/doca/services/telemetry/config/level_labels.ini`.

#### Sample `level_labels.ini`

The following is an example `level_labels.ini` file, defining global and per-device labels:

```
# lines starting with hash are ignored
# 2 level labels are supported - global and device
# global labels will be added to all metrics
# device labels will be added to metrics matching the device description

[global_labels]
# global labels to be added to all metrics
# format:
# label_name=label_value
hostname=myhost
ip=127.127.127.127

[device_labels]
# device labels will be added to metrics related to the device
# format:
# device_index_label=device_label_name1|device_label_value1|device_label_name2|device_label_value2
# where device_index_label is either an RDMA device name or PCI address
mlx5_0=rail|0|network|compute
mlx5_1=rail|1|network|compute
mlx5_2=rail|2|network|storage

[device_mapping]
# optional: mapping of device names to network interfaces and mst devices
# this is done internally by DTS, but can be overridden here
# add clear_auto_detected_mapping=true to clear the auto-detected mapping
# format:
# device_name=mst_device_name|net_interface_names
# in case of multiple net interfaces, separate them with comma

[data_types_mapping]
# internal data types, don't change this section if you don't know what you are doing
# format:
# data_type=index|device_type
# supported device_types: hca, netif, mst, fwctl, pci (comma-separated for multiple, e.g. mst,fwctl)
# pci indexes by the canonical PCI address - lower case, with the domain (0000:81:00.0); a sample
# carrying the short or the upper-case form of the same address still resolves
ethtool_event=device_name|netif
ppcc_eth=device_name|hca,mst
ifconfig_event=device_name|netif
amber_event=device_name|mst,fwctl
pci_=device_name|hca
apt_retx_event=device_name|hca

[source_id_mapping]
# device label mapping for the DOCA Exporter API (metrics API and events API)
# applications using the DOCA Exporter API send data with a source_id;
# this section maps each source_id to a device label lookup:
# the system reads the index field value from the data, resolves it to a
# device via [device_labels], and attaches that device's labels
# format:
# source_id=index_label|device_type
# supported device_types: hca, netif, mst, fwctl, pci (comma-separated for multiple, e.g. mst,fwctl)
```

#### Enabling Level Labels

1. Confirm that `level_labels.ini` is properly configured.

2. Add the following line to `dts_config.ini`:

    ```
    level-labels-file=/config/level_labels.ini
    ```

#### Monitoring and Reloading

DTS continuously monitors `level_labels.ini`. When a change is detected:

- The current telemetry process exits automatically
- DTS restarts within 60 seconds and loads the updated labels

This ensures label changes take effect without requiring manual restarts.

### Device Labels

In addition to the level labels file mentioned above, DTS can attach optional **device labels** to exported metrics so downstream systems (Prometheus, OpenTelemetry) can correlate telemetry with physical hardware. Both options are **off by default**, independent of each other, and apply to all configured time-series exporters (Prometheus scrape, OpenTelemetry, Remote Write).

Configure them in `dts_config.ini`.

#### PCI Label

`add-pci-address-label` adds a `pci` label to metrics that are tied to a network device (for example, series that include `hca`, `device_name`, or a network interface name).

The value is the device's **PCI BDF address** (for example `0000:21:00.0`), discovered from the host where DTS is running. This is useful for inventory, alerting, and joining metrics across nodes when device names differ.

```
add-pci-address-label=true
```

#### NUMA Node Label

`add-numa-node-label`adds a `numa_node` label to the same device-scoped metrics. This is more relevant for Vera Rubin where DTS runs on Bluefield4 in socket direct mode.

The value is the **host NUMA index** associated with the device, resolved via DOCA API when representors are available. On a plain host without representors mapping, the label is omitted rather than causing an error.

```
add-numa-node-label=true
```

#### Example

With both options enabled on a DPU with active representors, a scraped Prometheus series might look like:

```
port_xmit_bytes{data_type="counters", source="node-a", hca="mlx5_0", port="1", pci="0006:01:00.0", numa_node="0"}  12345 1782397595000
```

On a host deployment with PCI labeling enabled but no NUMA mapping, you would see `pci` only:

```
port_xmit_bytes{data_type="counters", source="node-b", hca="mlx5_0", port="1", pci="0000:21:00.0"}  9876 1782397595000
```

These labels work alongside other DTS labeling mechanisms such as `level-labels-file`; they do not replace static labels you define there.

## Telemetry Providers

Some providers are available based on different conditions (e.g., specific container mounts, device capabilities, Hardware versions, etc.). Such providers are described with their dependencies in their corresponding sections.

### Hardware & Network Providers

This category includes providers that interface directly with physical and virtual networking components. These tools collect low-level statistics (such as traffic volume, packet drops, and congestion control metrics) from network interfaces, eSwitches, and hardware ports.

#### Sysfs

The `sysfs` provider includes several components: `ib_port`, `hw_port`, `devices`, `ib_mr_cache`, `eth`, and `hwmon`. The schema for `sysfs` counters defines the exact counters available for each component.

Sysfs provider is enabled by default on BlueField.

By default, the following components are disabled when the `sysfs` provider is enabled:

- `ib_mr_cache`
- `rate`

You can enable the provider and selectively disable components. For example, to disable `eth`:

```
enable-provider=sysfs
disable-provider=sysfs.eth
```

`ib_port` and `ib_hw` are state counters collected per port and are only collected when the port is in an active state.

The `hwmon` component is supported only on BlueField-2 and BlueField-3.

To filter which counters are collected, you may use a `.cset` ([counterset](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Counterset-(.cset%29-File-Format)) file. This file must not contain aliases. Place the `.cset` file in the config directory (or any accessible directory in the container), and specify the path in the configuration:

```
sysfs-cset-path=/config/path/to/my.cset
```

Classic sysfs port counters can be filtered by the virtual port number that appears in the  
sysfs path under `/ports/<port>/`.

Use `sysfs-allowed-ports` to collect only selected ports:

```
sysfs-allowed-ports=60,62,64-72
```

Use `sysfs-excluded-ports` to skip selected ports:

```
sysfs-excluded-ports=63,70-72
```

Sysfs counters that cannot be collected yet, or are explicitly marked as uncollected/invalid, emit `-1` by default. As it may conflict with export protocol guidelines (I.e. exporting negative value for a non-zero counter), users can emit `0` instead of `-1` by setting:

```
sysfs-invalid-counter-value=0
```

Only -1 and 0 are supported for this parameter.

##### Counters List

- `ib_port` counters:

    ```
    {hca_name}:{port_num}:ib_port_state
    {hca_name}:{port_num}:VL15_dropped
    {hca_name}:{port_num}:excessive_buffer_overrun_errors
    {hca_name}:{port_num}:link_downed
    {hca_name}:{port_num}:link_error_recovery
    {hca_name}:{port_num}:local_link_integrity_errors
    {hca_name}:{port_num}:multicast_rcv_packets
    {hca_name}:{port_num}:multicast_xmit_packets
    {hca_name}:{port_num}:port_rcv_constraint_errors
    {hca_name}:{port_num}:port_rcv_data
    {hca_name}:{port_num}:port_rcv_errors
    {hca_name}:{port_num}:port_rcv_packets
    {hca_name}:{port_num}:port_rcv_remote_physical_errors
    {hca_name}:{port_num}:port_rcv_switch_relay_errors
    {hca_name}:{port_num}:port_xmit_constraint_errors
    {hca_name}:{port_num}:port_xmit_data
    {hca_name}:{port_num}:port_xmit_discards
    {hca_name}:{port_num}:port_xmit_packets
    {hca_name}:{port_num}:port_xmit_wait
    {hca_name}:{port_num}:symbol_error
    {hca_name}:{port_num}:unicast_rcv_packets
    {hca_name}:{port_num}:unicast_xmit_packets
    ```

- `ib_hw` counters:

    ```
    {hca_name}:{port_num}:hw_state
    {hca_name}:{port_num}:hw_duplicate_request
    {hca_name}:{port_num}:hw_implied_nak_seq_err
    {hca_name}:{port_num}:hw_lifespan
    {hca_name}:{port_num}:hw_local_ack_timeout_err
    {hca_name}:{port_num}:hw_out_of_buffer
    {hca_name}:{port_num}:hw_out_of_sequence
    {hca_name}:{port_num}:hw_packet_seq_err
    {hca_name}:{port_num}:hw_req_cqe_error
    {hca_name}:{port_num}:hw_req_cqe_flush_error
    {hca_name}:{port_num}:hw_req_remote_access_errors
    {hca_name}:{port_num}:hw_req_remote_invalid_request
    {hca_name}:{port_num}:hw_resp_cqe_error
    {hca_name}:{port_num}:hw_resp_cqe_flush_error
    {hca_name}:{port_num}:hw_resp_local_length_error
    {hca_name}:{port_num}:hw_resp_remote_access_errors
    {hca_name}:{port_num}:hw_rnr_nak_retry_err
    {hca_name}:{port_num}:hw_rx_atomic_requests
    {hca_name}:{port_num}:hw_rx_dct_connect
    {hca_name}:{port_num}:hw_rx_icrc_encapsulated
    {hca_name}:{port_num}:hw_rx_read_requests
    {hca_name}:{port_num}:hw_rx_write_requests
    ```

- `ib_mr_cache` counters:

    ```
    {hca_name}:mr_cache:size_{n}:cur
    {hca_name}:mr_cache:size_{n}:limit
    {hca_name}:mr_cache:size_{n}:miss
    {hca_name}:mr_cache:size_{n}:size
    ```

- `eth` counters:

    ```
    {hca_name}:{device_name}:eth_collisions
    {hca_name}:{device_name}:eth_multicast
    {hca_name}:{device_name}:eth_rx_bytes
    {hca_name}:{device_name}:eth_rx_compressed
    {hca_name}:{device_name}:eth_rx_crc_errors
    {hca_name}:{device_name}:eth_rx_dropped
    {hca_name}:{device_name}:eth_rx_errors
    {hca_name}:{device_name}:eth_rx_fifo_errors
    {hca_name}:{device_name}:eth_rx_frame_errors
    {hca_name}:{device_name}:eth_rx_length_errors
    {hca_name}:{device_name}:eth_rx_missed_errors
    {hca_name}:{device_name}:eth_rx_nohandler
    {hca_name}:{device_name}:eth_rx_over_errors
    {hca_name}:{device_name}:eth_rx_packets
    {hca_name}:{device_name}:eth_tx_aborted_errors
    {hca_name}:{device_name}:eth_tx_bytes
    {hca_name}:{device_name}:eth_tx_carrier_errors
    {hca_name}:{device_name}:eth_tx_compressed
    {hca_name}:{device_name}:eth_tx_dropped
    {hca_name}:{device_name}:eth_tx_errors
    {hca_name}:{device_name}:eth_tx_fifo_errors
    {hca_name}:{device_name}:eth_tx_heartbeat_errors
    {hca_name}:{device_name}:eth_tx_packets
    {hca_name}:{device_name}:eth_tx_window_errors
    ```

- `devices` counters

    ```
    {hca_name}:current_link_width
    {hca_name}:current_link_speed
    {hca_name}:max_link_speed
    {hca_name}:max_link_width
    ```

- BlueField-2 `hwmon` counters:

    ```
    {hwmon_name}:{l3cache}:CYCLES
    {hwmon_name}:{l3cache}:HITS_BANK0
    {hwmon_name}:{l3cache}:HITS_BANK1
    {hwmon_name}:{l3cache}:MISSES_BANK0
    {hwmon_name}:{l3cache}:MISSES_BANK1
    {hwmon_name}:{pcie}:IN_C_BYTE_CNT
    {hwmon_name}:{pcie}:IN_C_PKT_CNT
    {hwmon_name}:{pcie}:IN_NP_BYTE_CNT
    {hwmon_name}:{pcie}:IN_NP_PKT_CNT
    {hwmon_name}:{pcie}:IN_P_BYTE_CNT
    {hwmon_name}:{pcie}:IN_P_PKT_CNT
    {hwmon_name}:{pcie}:OUT_C_BYTE_CNT
    {hwmon_name}:{pcie}:OUT_C_PKT_CNT
    {hwmon_name}:{pcie}:OUT_NP_BYTE_CNT
    {hwmon_name}:{pcie}:OUT_NP_PKT_CNT
    {hwmon_name}:{pcie}:OUT_P_PKT_CNT
    {hwmon_name}:{tile}:MEMORY_READS
    {hwmon_name}:{tile}:MEMORY_WRITES
    {hwmon_name}:{tile}:MSS_NO_CREDIT
    {hwmon_name}:{tile}:VICTIM_WRITE
    {hwmon_name}:{tilenet}:CDN_DIAG_C_OUT_OF_CRED
    {hwmon_name}:{tilenet}:CDN_REQ
    {hwmon_name}:{tilenet}:DDN_REQ
    {hwmon_name}:{tilenet}:NDN_REQ
    {hwmon_name}:{trio}:TDMA_DATA_BEAT
    {hwmon_name}:{trio}:TDMA_PBUF_MAC_AF
    {hwmon_name}:{trio}:TDMA_RT_AF
    {hwmon_name}:{trio}:TPIO_DATA_BEAT
    {hwmon_name}:{triogen}:TX_DAT_AF
    {hwmon_name}:{triogen}:TX_DAT_AF
    ```

- BlueField-3 `hwmon` counters:

    ```
    {hwmon_name}:{llt}:GDC_BANK0_RD_REQ
    {hwmon_name}:{llt}:GDC_BANK1_RD_REQ
    {hwmon_name}:{llt}:GDC_BANK0_WR_REQ
    {hwmon_name}:{llt}:GDC_BANK1_WR_REQ
    {hwmon_name}:{llt_miss}:GDC_MISS_MACHINE_RD_REQ
    {hwmon_name}:{llt_miss}:GDC_MISS_MACHINE_WR_REQ
    {hwmon_name}:{mss}:SKYLIB_DDN_TX_FLITS
    {hwmon_name}:{mss}:SKYLIB_DDN_RX_FLITS
    ```

- `rate` counters – calculated counters showing the rate of raw counters of other components. Such counters are identified by a `_rate` suffix which correspond to the original raw counter name they track.

##### Port Counters

The following parameters are located in `/sys/class/infiniband/mlx5_0/ports/1/counters`.

| **Counter** | **Description** | **InfiniBand Spec Name** | **Group** |
|---|---|---|---|
| `port_rcv_data` | The total number of data octets, divided by 4, (counting in double words, 32 bits), received on all VLs from the port. | `PortRcvData` | Informative |
| `port_rcv_packets` | Total number of packets (this may include packets containing Errors. This is 64 bit counter. | `PortRcvPkts` | Informative |
| `port_multicast_rcv_packets` | Total number of multicast packets, including multicast packets containing errors. | `PortMultiCastRcvPkts` | Informative |
| `port_unicast_rcv_packets` | Total number of unicast packets, including unicast packets containing errors. | `PortUnicastRcvPkts` | Informative |
| `port_xmit_data` | The total number of data octets, divided by 4, (counting in double words, 32 bits), transmitted on all VLs from the port. | `PortXmitData` | Informative |
| `port_xmit_packets` `port_xmit_packets_64` | Total number of packets transmitted on all VLs from this port. This may include packets with errors. This is 64 bit counter. | `PortXmitPkts` | Informative |
| `port_rcv_switch_relay_errors` | Total number of packets received on the port that were discarded because they could not be forwarded by the switch relay. | `PortRcvSwitchRelayErrors` | Error |
| `port_rcv_errors` | Total number of packets containing an error that were received on the port. | `PortRcvErrors` | Informative |
| `port_rcv_constraint_errors` | Total number of packets received on the switch physical port and are discarded. | `PortRcvConstraintErrors` | Error |
| `local_link_integrity_errors` | The number of times that the count of local physical errors exceeded the threshold specified by `LocalPhyErrors`. | `LocalLinkIntegrityErrors` | Error |
| `port_xmit_wait` | The number of ticks during which the port had data to transmit but no data was sent during the entire tick (either because of insufficient credits or because of lack of arbitration). | `PortXmitWait` | Informative |
| `port_multicast_xmit_packets` | Total number of multicast packets transmitted on all VLs from the port. This may include multicast packets with errors. | `PortMultiCastXmitPkts` | Informative |
| `port_unicast_xmit_packets` | Total number of unicast packets transmitted on all VLs from the port. This may include unicast packets with errors. | `PortUnicastXmitPkts` | Informative |
| `port_xmit_discards` | Total number of outbound packets discarded by the port because the port is down or congested. | `PortXmitDiscards` | Error |
| `port_xmit_constraint_errors` | Total number of packets not transmitted from the switch physical port. | `PortXmitConstraintErrors` | Error |
| `port_rcv_remote_physical_errors` | Total number of packets marked with the EBP delimiter received on the port. | `PortRcvRemotePhysicalErrors` | Error |
| `symbol_error` | Total number of minor link errors detected on one or more physical lanes. | `SymbolErrorCounter` | Error |
| `VL15_dropped` | Number of incoming VL15 packets dropped due to resource limitations (e.g., lack of buffers) of the port. | `VL15Dropped` | Error |
| `link_error_recovery` | Total number of times the Port Training state machine has successfully completed the link error recovery process. | `LinkErrorRecoveryCounter` | Error |
| `link_downed` | Total number of times the Port Training state machine has failed the link error recovery process and downed the link. | `LinkDownedCounter` | Error |

##### Hardware Counters

The hardware counters, found under `/sys/class/infiniband/mlx5_0/ports/1/hw_counters/`, are counted per function and exposed on the function. Some counters are not counted per function. These counters are commented with a relevant comment.

| **Counter** | **Description** | **Group** |
|---|---|---|
| `duplicate_request` | Number of received packets. A duplicate request is a request that had been previously executed. | Error |
| `implied_nak_seq_err` | Number of times the requested decided an ACK. with a PSN larger than the expected PSN for an RDMA read or response. | Error |
| `lifespan` | The maximum period in ms which defines the aging of the counter reads. Two consecutive reads within this period might return the same values | Informative |
| `local_ack_timeout_err` | The number of times QP's ack timer expired for RC, XRC, DCT QPs at the sender side. The QP retry limit was not exceeded, therefore it is still recoverable error. | Error |
| `np_cnp_sent` | The number of CNP packets sent by the Notification Point when it noticed congestion experienced in the RoCEv2 IP header (ECN bits). | Informative |
| `np_ecn_marked_roce_packets` | The number of RoCEv2 packets received by the notification point which were marked for experiencing the congestion (ECN bits where '11' on the ingress RoCE traffic) . | Informative |
| `out_of_buffer` | The number of drops occurred due to lack of WQE for the associated QPs. | Error |
| `out_of_sequence` | The number of out of sequence packets received. | Error |
| `packet_seq_err` | The number of NAK sequence error packets received. The QP retry limit was not exceeded. | Error |
| `req_cqe_error` | The number of times requester detected CQEs completed with errors. | Error |
| `req_cqe_flush_error` | The number of times requester detected CQEs completed with flushed errors. | Error |
| `req_remote_access_errors` | The number of times requester detected remote access errors. | Error |
| `req_remote_invalid_request` | The number of times requester detected remote invalid request errors. | Error |
| `resp_cqe_error` | The number of times responder detected CQEs completed with errors. | Error |
| `resp_cqe_flush_error` | The number of times responder detected CQEs completed with flushed errors. | Error |
| `resp_local_length_error` | The number of times responder detected local length errors. | Error |
| `resp_remote_access_errors` | The number of times responder detected remote access errors. | Error |
| `rnr_nak_retry_err` | The number of received RNR NAK packets. The QP retry limit was not exceeded. | Error |
| `rp_cnp_handled` | The number of CNP packets handled by the Reaction Point HCA to throttle the transmission rate. | Informative |
| `rp_cnp_ignored` | The number of CNP packets received and ignored by the Reaction Point HCA. This counter should not raise if RoCE Congestion Control was enabled in the network. If this counter raise, verify that ECN was enabled on the adapter. See [HowTo Configure DCQCN (RoCE CC) values for ConnectX-4 (Linux)](https://enterprise-support.nvidia.com/s/article/howto-configure-dcqcn--roce-cc--values-for-connectx-4--linux-x). | Error |
| `rx_atomic_requests` | The number of received ATOMIC request for the associated QPs. | Informative |
| `rx_dct_connect` | The number of received connection request for the associated DCTs. | Informative |
| `rx_read_requests` | The number of received READ requests for the associated QPs. | Informative |
| `rx_write_requests` | The number of received WRITE requests for the associated QPs. | Informative |
| `rx_icrc_encapsulated` | The number of RoCE packets with ICRC errors. | Error |
| `roce_adp_retrans` | Counts the number of adaptive retransmissions for RoCE traffic | Informative |
| `roce_adp_retrans_to` | Counts the number of times RoCE traffic reached timeout due to adaptive retransmission | Informative |
| `roce_slow_restart` | Counts the number of times RoCE slow restart was used | Informative |
| `roce_slow_restart_cnps` | Counts the number of times RoCE slow restart generated CNP packets | Informative |
| `roce_slow_restart_trans` | Counts the number of times RoCE slow restart changed state to slow restart | Informative |
| `roce_slow_restart` | Counts the number of times RoCE traffic reached timeout due to adaptive retransmission | Informative |

##### Debug Status Counters

The following parameters are located in `/sys/class/net/<interface>/debug`.

| Parameter | Description | Default |
|---|---|---|
| `lro_timeout` | Sets the LRO timer period value in usecs, which is used as the LRO session expiration time. Example: `cat /sys/class/net/eth2/debug/lro_timeout`, with output `Actual timeout: 32` and `Supported timeout: 8 16 32 1024`. | `32` |
| `link_down_reason` | Link down reason lets you query why the link is not coming up. Example: `cat /sys/class/net/ethXX/debug/link_down_reason`, with output `monitor_opcode: 0x0` and `status_message: The port is Active`. See the *NVIDIA Adapters Programmer’s Reference Manual (PRM)* for all possible options (PDDR register). | N/A |

##### Power Thermal Counters

The `bf_ptm` component is no longer supported. If you enable the component, DTS prints a warning and continues to run. DTS does not provide another way to collect BlueField-3 power and thermal counters.

To read BlueField-3 power and thermal data without DTS, use these tools:

- For temperature data, run `sensors` (lm-sensors) on the BlueField OS.
- For power data, use `mlxreg` on the host to read the Management Voltage and Current Register (MVCR).

The `active_power_profile` and `error_state` counters are no longer available.

#### Ethtool Counters

Ethtool counters provide a comprehensive list of hardware and software statistics generated by the [Ethtool utility](https://linux.die.net/man/8/ethtool) on a per-device basis. These counters are essential for monitoring traffic flow, offload efficiency, and identifying network or device errors.

##### Counter Groups

Counters are categorized by their origin location within the datapath:

- Ring: Software ring counters.
- Software Port: An aggregation of software ring counters.
- vPort: Traffic and drop counters related to internal steering or buffer availability.
    - Troubleshooting: Errors here often indicate issues internal to the BlueField DPU.
    - Scope: Includes standard Ethernet traffic (including raw) and RDMA/RoCE traffic.
- Physical Port: Counters for the physical port connecting the BlueField DPU to the network.
    - Troubleshooting: Errors here usually indicate physical link issues (cable/transceiver) or external network switch issues.
    - Standards: Includes IEEE 802.3, RFC 2863, RFC 2819, RFC 3635, flow control, and FEC counters.
    - Note: Physical port counters are not exposed to virtual machines.
- Priority Port: A subset of physical port counters, broken down per priority level per port.

##### Counter Types

Within each group, counters are classified by their function:

- Traffic Informative: General traffic volume tracking used for load estimation and debugging.
- Traffic Acceleration [A]: Tracks traffic processed by NVIDIA hardware offloads or drivers.
- Error Counters: Tracks dropped packets or malformed frames. Increments in these counters typically indicate a problem.

##### Acceleration Mechanism Counters

Specific hardware offload mechanisms have dedicated counters to verify efficiency:

- TCP Segmentation Offload (TSO): Tracks outbound throughput improvements where the kernel buffers multiple packets into a single large buffer, which the BlueField hardware then splits into individual packets.
- Large Receive Offload (LRO): Tracks inbound throughput improvements where multiple incoming packets of a single stream are aggregated into a single buffer.
- CQE Compress: Tracks the compression of Completion Queue Events (CQE), used to spare PCIe bandwidth and improve performance.
- CHECKSUM: Tracks TCP checksum calculations performed by the BlueField hardware. Statuses include:
    - `CHECKSUM_UNNECESSARY`: No checksum needed.
    - `CHECKSUM_NONE`: No acceleration was used.
    - `CHECKSUM_COMPLETE`: Device verified the checksum for the entire packet.
    - `CHECKSUM_PARTIAL`: Device provided partial checksum validation.

##### Configuration Parameters

To configure which interfaces are monitored and what data is collected, use the following parameters in your configuration file.

###### Interface Selection

Define which network interfaces to monitor using a comma-separated list.

```
ethtool-interfaces=enp1s0f0,enp1s0f1,enp1s0f2
```

By default, the system uses "contains" matching (any interface name containing the string is matched). To force an exact match, set:

```
ethtool-interfaces-match-method=exact
```

###### Fieldset Customization (Filtering)

To customize exactly which fields are included in the collected data, point to a fieldset configuration file (`.fset`).

```
ethtool-fieldset-file=/config/ethtool.fset
```

The file should reside in the DTS config folder. This example filters for Receive (Rx) and Transmit (Tx) pause control counters:

```
[ethtool_event_*]
rx_pause_ctrl_phy
tx_pause_ctrl_phy
```

##### Ring/Software Port Counters

The following counters are available per ring or software port.

These counters provide information on the amount of traffic accelerated by the BlueField. The counters tally the accelerated traffic in addition to the standard counters which tally that (i.e. accelerated traffic is counted twice).

The counter names in the table below refers to both ring and port counters. the notation for ring counters includes the `[i]` index without the braces. the notation for port counters does not include the `[i]`. a counter name `rx[i]_packets` will be printed as `rx0_packets` for ring 0 and `rx_packets` for the software port

| **Counter** | **Description** | **Type** |
|---|---|---|
| `rx[i]_packets` | The number of packets received on ring i. | Informative |
| `rx[i]_bytes` | The number of bytes received on ring i. | Informative |
| `tx[i]_packets` | The number of packets transmitted on ring i. | Informative |
| `tx[i]_bytes` | The number of bytes transmitted on ring i. | Informative |
| `tx[i]_tso_packets` | The number of TSO packets transmitted on ring i [A]. | Acceleration |
| `tx[i]_tso_bytes` | The number of TSO bytes transmitted on ring i [A]. | Acceleration |
| `tx[i]_tso_inner_packets` | The number of TSO packets which are indicated to be carry internal encapsulation transmitted on ring i [A] | Acceleration |
| `tx[i]_tso_inner_bytes` | The number of TSO bytes which are indicated to be carry internal encapsulation transmitted on ring i [A]. | Acceleration |
| `rx[i]_lro_packets` | The number of LRO packets received on ring i [A]. | Acceleration |
| `rx[i]_lro_bytes` | The number of LRO bytes received on ring i [A]. | Acceleration |
| `rx[i]_csum_unnecessary` | Packets received with a `CHECKSUM_UNNECESSARY` on ring i [A]. | Acceleration |
| `rx[i]_csum_none` | Packets received with `CHECKSUM_NONE` on ring i [A]. | Acceleration |
| `rx[i]_csum_complete` | Packets received with a `CHECKSUM_COMPLETE` on ring i [A]. | Acceleration |
| `rx[i]_csum_unnecessary_inner` | Packets received with inner encapsulation with a CHECK_SUM UNNECESSARY on ring i [A]. | Acceleration |
| `tx[i]_csum_partial` | Packets transmitted with a `CHECKSUM_PARTIAL` on ring i [A]. | Acceleration |
| `tx[i]_csum_partial_inner` | Packets transmitted with inner encapsulation with a CHECKSUM_PARTIAL on ring i [A]. | Acceleration |
| `tx[i]_csum_none` | Packets transmitted with no hardware checksum acceleration on ring i. | Informative |
| `tx[i]_stopped` `tx_queue_stopped` | Events where SQ was full on ring i. If this counter is increased, check the amount of buffers allocated for transmission. | Error |
| `tx[i]_wake` `tx_queue_wake` | Events where SQ was full and has become not full on ring i. | Error |
| `tx[i]_dropped` `tx_queue_dropped` | Packets transmitted that were dropped due to DMA mapping failure on ring i. If this counter is increased, check the amount of buffers allocated for transmission. | Error |
| `rx[i]_wqe_err` | The number of wrong opcodes received on ring i. | Error |
| `tx[i]_nop` | The number of no WQEs (empty WQEs) inserted to the SQ (related to ring i) due to the reach of the end of the cyclic buffer. When reaching near to the end of cyclic buffer the driver may add those empty WQEs to avoid handling a state the a WQE start in the end of the queue and ends in the beginning of the queue. This is a normal condition. | Informative |
| `rx[i]_mpwqe_frag` | The number of WQEs that failed to allocate compound page and hence fragmented MPWQE's (multipacket WQEs) were used on ring i. If this counter raise, it may suggest that there is no enough memory for large pages, the driver allocated fragmented pages. This is not abnormal condition. | Informative |
| `rx[i]_mpwqe_filler_cqes` | The number of filler CQEs events that where issued on ring i. | Informative |
| `rx[i]_cqe_compress_blks` | The number of receive blocks with CQE compression on ring i [A]. | Acceleration |
| `rx[i]_cqe_compress_pkts` | The number of receive packets with CQE compression on ring i [A]. | Acceleration |
| `rx[i]_cache_reuse` | The number of events of successful reuse of a page from a driver's internal page cache | Acceleration |
| `rx[i]_cache_full` | The number of events of full internal page cache where driver can't put a page back to the cache for recycling (page will be freed) | Acceleration |
| `rx[i]_cache_empty` | The number of events where cache was empty - no page to give. driver shall allocate new page | Acceleration |
| `rx[i]_cache_busy` | The number of events where cache head was busy and cannot be recycled. driver allocated new page | Acceleration |
| `rx[i]_xmit_more` | The number of packets sent with `xmit_more` indication set on the skbuff (no doorbell) | Acceleration |
| `tx[i]_cqes` | The number of completions received on the CQ of TX ring. | Informative |
| `ch[i]_poll` | The number of invocations of [NAPI](https://en.wikipedia.org/wiki/New_API) poll of channel. | Informative |
| `ch[i]_arm` | The number of times the NAPI poll function completed and armed the completion queues on channel | Informative |
| `ch[i]_aff_change` | The number of times the NAPI poll function explicitly stopped execution on a CPU due to a change in affinity, on channel. | Informative |
| `rx[i]_congst_umr` | The number of times an outstanding UMR request is delayed due to congestion, on ring. | Error |
| `ch[i]_events` | The number of hard interrupt events on the completion queues of channel. | Informative |
| `rx[i]_mpwqe_filler_strides` | The number of strides consumed by filler CQEs on ring. | Informative |
| `rx[i]_xdp_tx_xmit` | The number of packets forwarded back to the port due to XDP program XDP_TX action (bouncing). these packets are not counted by other software counters. These packets are counted by physical port and vPort counters. | Informative |
| `rx[i]_xdp_tx_full` | The number of packets that should have been forwarded back to the port due to `XDP_TX` action but were dropped due to full tx queue. these packets are not counted by other software counters. These packets are counted by physical port and vPort counters You may open more rx queues and spread traffic rx over all queues and/or increase rx ring size. | Error |
| `rx[i]_xdp_tx_err` | The number of times an XDP_TX error such as frame too long and frame too short occurred on `XDP_TX` ring of RX ring. | Error |
| `rx[i]_xdp_tx_cqes` `rx_xdp_tx_cqe` | The number of completions received on the CQ of the XDP-TX ring. | Informative |
| `rx[i]_xdp_drop` | The number of packets dropped due to XDP program `XDP_DROP` action. these packets are not counted by other software counters. These packets are counted by physical port and vPort counters. | Informative |
| `rx[i]_xdp_redirect` | The number of times an XDP redirect action has been triggered on ring. | Acceleration |
| `tx[i]_xdp_xmit` | The number of packets redirected to the interface (due to XDP redirect). These packets are not counted by other software counters. These packets are counted by physical port and vPort counters. | Informative |
| `tx[i]_xdp_full` | The number of packets redirected to the interface (due to XDP redirect) but were dropped due to the Tx queue being full. These packets are not counted by other software counters. Users may enlarge Tx queues. | Informative |
| `tx[i]_xdp_err` | The number of packets redirected to the interface (due to XDP redirect) but were dropped due to an error (e.g., frame too long and frame too short). | Error |
| `tx[i]_xdp_cqes` | The number of completions received for packets redirected to the interface (due to XDP redirect) on the CQ. | Informative |
| `rx[i]_cache_waive` | The number of cache evacuation. This can occur due to page move to another NUMA node or page was pfmemalloc-ed and should be freed as soon as possible. | Acceleration |

##### vPort Counters

Counters on the eswitch port that is connected to the vNIC.

| **Counter** | **Description** | **Type** |
|---|---|---|
| `rx_vport_unicast_packets` | Unicast packets received, steered to a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `rx_vport_unicast_bytes` | Unicast bytes received, steered to a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `tx_vport_unicast_packets` | Unicast packets transmitted, steered from a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `tx_vport_unicast_bytes` | Unicast bytes transmitted, steered from a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `rx_vport_multicast_packets` | Multicast packets received, steered to a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `rx_vport_multicast_bytes` | Multicast bytes received, steered to a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `tx_vport_multicast_packets` | Multicast packets transmitted, steered from a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `tx_vport_multicast_bytes` | Multicast bytes transmitted, steered from a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `rx_vport_broadcast_packets` | Broadcast packets received, steered to a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `rx_vport_broadcast_bytes` | Broadcast bytes received, steered to a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `tx_vport_broadcast_packets` | Broadcast packets transmitted, steered from a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `tx_vport_broadcast_bytes` | Broadcast packets transmitted, steered from a port including raw Ethernet QP/DPDK traffic, excluding RDMA traffic | Informative |
| `rx_vport_rdma_unicast_packets` | RDMA unicast packets received, steered to a port (counters counts RoCE/UD/RC traffic) [A] | Acceleration |
| `rx_vport_rdma_unicast_bytes` | RDMA unicast bytes received, steered to a port (counters counts RoCE/UD/RC traffic) [A] | Acceleration |
| `tx_vport_rdma_unicast_packets` | RDMA unicast packets transmitted, steered from a port (counters counts RoCE/UD/RC traffic) [A] | Acceleration |
| `tx_vport_rdma_unicast_bytes` | RDMA unicast bytes transmitted, steered from a port (counters counts RoCE/UD/RC traffic) [A] | Acceleration |
| `rx_vport_ rdma _multicast_packets` | RDMA multicast packets received, steered to a port (counters counts RoCE/UD/RC traffic) [A] | Acceleration |
| `rx_vport_ rdma _multicast_bytes` | RDMA multicast bytes received, steered to a port (counters counts RoCE/UD/RC traffic) [A] | Acceleration |
| `tx_vport_ rdma _multicast_packets` | RDMA multicast packets transmitted, steered from a port (counters counts RoCE/UD/RC traffic) [A] | Acceleration |
| `tx_vport_ rdma _multicast_bytes` | RDMA multicast bytes transmitted, steered from a port (counters counts RoCE/UD/RC traffic) [A] | Acceleration |
| `rx_steer_missed_packets` | Number of packets received by the NIC but discarded due to not matching any flow in the NIC flow table. | Error |
| `rx_packets` | Representor only: packets received, that were handled by the hypervisor. | Informative |
| `rx_bytes` | Representor only: bytes received, that were handled by the hypervisor. | Informative |
| `tx_packets` | Representor only: packets transmitted which have been handled by the hypervisor. | Informative |
| `tx_bytes` | Representor only: bytes transmitted which have been handled by the hypervisor. | Informative |

##### Physical Port Counters

The physical port counters are the counters on the external port connecting adapter to the network. This measuring point holds information on standardized counters like IEEE 802.3, RFC2863, RFC 2819, RFC 3635 and additional counters like flow control, FEC and more.

| **Counter** | **Description** | **Type** |
|---|---|---|
| `rx_packets_phy` | The number of packets received on the physical port. This counter doesn’t include packets that were discarded due to FCS, frame size and similar errors. | Informative |
| `tx_packets_phy` | The number of packets transmitted on the physical port. | Informative |
| `rx_bytes_phy` | The number of bytes received on the physical port, including Ethernet header and FCS. | Informative |
| `tx_bytes_phy` | The number of bytes transmitted on the physical port. | Informative |
| `rx_multicast_phy` | The number of multicast packets received on the physical port. | Informative |
| `tx_multicast_phy` | The number of multicast packets transmitted on the physical port. | Informative |
| `rx_broadcast_phy` | The number of broadcast packets received on the physical port. | Informative |
| `tx_broadcast_phy` | The number of broadcast packets transmitted on the physical port. | Informative |
| `rx_crc_errors_phy` | The number of dropped received packets due to frame check sequence (FCS) error on the physical port. If this counter is increased in high rate, check the link quality using `rx_symbol_error_phy` and `rx_corrected_bits_phy` counters below. | Error |
| `rx_in_range_len_errors_phy` | The number of received packets dropped due to length/type errors on a physical port. | Error |
| `rx_out_of_range_len_phy` | The number of received packets dropped due to length greater than allowed on a physical port. If this counter is increasing, it implies that the peer connected to the adapter has a larger MTU configured. Using same MTU configuration shall resolve this issue. | Error |
| `rx_oversize_pkts_phy` | The number of dropped received packets due to length which exceed MTU size on a physical port. If this counter is increasing, it implies that the peer connected to the adapter has a larger MTU configured. Using same MTU configuration shall resolve this issue. | Error |
| `rx_symbol_err_phy` | The number of received packets dropped due to physical coding errors (symbol errors) on a physical port. | Error |
| `rx_mac_control_phy` | The number of MAC control packets received on the physical port. | Informative |
| `tx_mac_control_phy` | The number of MAC control packets transmitted on the physical port. | Informative |
| `rx_pause_ctrl_phy` | The number of link layer pause packets received on a physical port. If this counter is increasing, it implies that the network is congested and cannot absorb the traffic coming from to the adapter. | Informative |
| `tx_pause_ctrl_phy` | The number of link layer pause packets transmitted on a physical port. If this counter is increasing, it implies that the NIC is congested and cannot absorb the traffic coming from the network. | Informative |
| `rx_unsupported_op_phy` | The number of MAC control packets received with unsupported opcode on a physical port. | Error |
| `rx_discards_phy` | The number of received packets dropped due to lack of buffers on a physical port. If this counter is increasing, it implies that the adapter is congested and cannot absorb the traffic coming from the network. | Error |
| `tx_discards_phy` | The number of packets which were discarded on transmission, even no errors were detected. the drop might occur due to link in down state, head of line drop, pause from the network, etc. | Error |
| `tx_errors_phy` | The number of transmitted packets dropped due to a length which exceed MTU size on a physical port. | Error |
| `rx_undersize_pkts_phy` | The number of received packets dropped due to length which is shorter than 64 bytes on a physical port. If this counter is increasing, it implies that the peer connected to the adapter has a non-standard MTU configured or malformed packet had arrived. | Error |
| `rx_fragments_phy` | The number of received packets dropped due to a length which is shorter than 64 bytes and has FCS error on a physical port. If this counter is increasing, it implies that the peer connected to the adapter has a non-standard MTU configured. | Error |
| `rx_jabbers_phy` | The number of received packets d due to a length which is longer than 64 bytes and had FCS error on a physical port. | Error |
| `rx_64_bytes_phy` | The number of packets received on the physical port with size of 64 bytes. | Informative |
| `rx_65_to_127_bytes_phy` | The number of packets received on the physical port with size of 65 to 127 bytes. | Informative |
| `rx_128_to_255_bytes_phy` | The number of packets received on the physical port with size of 128 to 255 bytes. | Informative |
| `rx_256_to_511_bytes_phy` | The number of packets received on the physical port with size of 256 to 512 bytes. | Informative |
| `rx_512_to_1023_bytes_phy` | The number of packets received on the physical port with size of 512 to 1023 bytes. | Informative |
| `rx_1024_to_1518_bytes_phy` | The number of packets received on the physical port with size of 1024 to 1518 bytes. | Informative |
| `rx_1519_to_2047_bytes_phy` | The number of packets received on the physical port with size of 1519 to 2047 bytes. | Informative |
| `rx_2048_to_4095_bytes_phy` | The number of packets received on the physical port with size of 2048 to 4095 bytes. | Informative |
| `rx_4096_to_8191_bytes_phy` | The number of packets received on the physical port with size of 4096 to 8191 bytes. | Informative |
| `rx_8192_to_10239_bytes_phy` | The number of packets received on the physical port with size of 8192 to 10239 bytes. | Informative |
| `link_down_events_phy` | The number of times where the link operative state changed to down. In case this counter is increasing it may imply on port flapping. You may need to replace the cable/transceiver. | Error |
| `rx_out_of_buffer` | Number of times receive queue had no software buffers allocated for the adapter's incoming traffic. | Error |
| `module_bus_stuck` | The number of times that module's I2C bus (data or clock) short-wire was detected. You may need to replace the cable/transceiver. | Error |
| `module_high_temp` | The number of times that the module temperature was too high. If this issue persists, you may need to check the ambient temperature or replace the cable/transceiver module. | Error |
| `module_bad_shorted` | The number of times that the module cables were shorted. You may need to replace the cable/transceiver module. | Error |
| `module_unplug` | The number of times that module was ejected. | Informative |
| `rx_buffer_passed_thres_phy` | The number of events where the port receive buffer was over 85% full. | Informative |
| `tx_pause_storm_warning_events` | The number of times the device was sending pauses for a long period of time. | Informative |
| `tx_pause_storm_error_events` | The number of times the device was sending pauses for a long period of time, reaching time out and disabling transmission of pause frames. on the period where pause frames were disabled, drop could have been occurred. | Error |
| `rx[i]_buff_alloc_err / rx_buff_alloc_err` | Failed to allocate a buffer to received packet (or SKB) on port (or per ring) | Error |
| `rx_bits_phy` | This counter provides information on the total amount of traffic that could have been received and can be used as a guideline to measure the ratio of errored traffic in `rx_pcs_symbol_err_phy` and `rx_corrected_bits_phy`**.** | Informative |
| `rx_pcs_symbol_err_phy` | This counter counts the number of symbol errors that wasn’t corrected by FEC correction algorithm or that FEC algorithm was not active on this interface. If this counter is increasing, it implies that the link between the NIC and the network is suffering from high BER, and that traffic is lost. You may need to replace the cable/transceiver. The error rate is the number of `rx_pcs_symbol_err_phy` divided by the number of `rx_phy_bits` on a specific time frame. | Error |
| `rx_corrected_bits_phy` | The number of corrected bits on this port according to active FEC (RS/FC). If this counter is increasing, it implies that the link between the NIC and the network is suffering from high BER. The corrected bit rate is the number of `rx_corrected_bits_phy` divided by the number of `rx_phy_bits` on a specific time frame | Error |
| `phy_raw_errors_lane[l]` | This counter counts the number of physical raw errors per lane [l] index. The counter counts errors before FEC corrections. If this counter is increasing, it implies that the link between the NIC and the network is suffering from high BER, and that traffic might be lost. You may need to replace the cable/transceiver. Please check in accordance with `rx_corrected_bits_phy`. | Error |

##### Priority Port Counters

The following counters are physical port counters that being counted per L2 priority (0-7).

`p` in the counter name represents the priority.

| **Counter** | **Description** | **Type** |
|---|---|---|
| `rx_prio[p]_bytes` | The number of bytes received with priority p on the physical port. | Informative |
| `rx_prio[p]_packets` | The number of packets received with priority p on the physical port. | Informative |
| `tx_prio[p]_bytes` | The number of bytes transmitted on priority p on the physical port. | Informative |
| `tx_prio[p]_packets` | The number of packets transmitted on priority p on the physical port. | Informative |
| `rx_prio[p]_pause` | The number of pause packets received with priority p on a physical port. If this counter is increasing, it implies that the network is congested and cannot absorb the traffic coming from the adapter. | Informative |
| `rx_prio[p]_pause_duration` | The duration of pause received (in microSec) on priority p on the physical port. The counter represents the time the port did not send any traffic on this priority. If this counter is increasing, it implies that the network is congested and cannot absorb the traffic coming from the adapter. | Informative |
| `rx_prio[p]_pause_transition` | The number of times a transition from Xoff to Xon on priority p on the physical port has occurred. | Informative |
| `tx_prio[p]_pause` | The number of pause packets transmitted on priority p on a physical port. If this counter is increasing, it implies that the adapter is congested and cannot absorb the traffic coming from the network. | Informative |
| `tx_prio[p]_pause_duration` | The duration of pause transmitter (in microSec) on priority p on the physical port. | Informative |
| `rx_prio[p]_buf_discard` | The number of packets discarded by device due to lack of per host receive buffers. | Informative |
| `rx_prio[p]_cong_discard` | The number of packets discarded by device due to per host congestion. | Informative |
| `rx_prio[p]_marked` | The number of packets ecn marked by device due to per host congestion. | Informative |
| `rx_prio[p]_discard` | The number of packets discarded by device due to lack of receive buffers. | Infornative |

##### Device Counters

| **Counter** | **Description** | **Type** |
|---|---|---|
| `rx_pci_signal_integrity` | Counts physical layer PCIe signal integrity errors, the number of transitions to recovery due to Framing errors and CRC (dlp and tlp). If this counter is raising, try moving the adapter card to a different slot to rule out a bad PCIe slot. Validate that you are running with the latest firmware available and latest server BIOS version. | Error |
| `tx_pci_signal_integrity` | Counts physical layer PCIe signal integrity errors, the number of transition to recovery initiated by the other side (moving to recovery due to getting TS/EIEOS). If this counter is raising, try moving the adapter card to a different slot to rule out a bad PCI slot. Validate that you are running with the latest firmware available and latest server BIOS version. | Error |
| `outbound_pci_buffer_overflow` | The number of packets dropped due to pci buffer overflow. If this counter is raising in high rate, it might indicate that the receive traffic rate for a host is larger than the PCIe bus and therefore a congestion occurs. | Informative |
| `outbound_pci_stalled_rd` | The percentage (in the range 0...100) of time within the last second that the NIC had outbound non-posted reads requests but could not perform the operation due to insufficient posted credits. | Informative |
| `outbound_pci_stalled_wr` | The percentage (in the range 0...100) of time within the last second that the NIC had outbound posted writes requests but could not perform the operation due to insufficient posted credits. | Informative |
| `outbound_pci_stalled_rd_events` | The number of seconds where `outbound_pci_stalled_rd` was above 30%. | Informative |
| `outbound_pci_stalled_wr_events` | The number of seconds where `outbound_pci_stalled_wr` was above 30%. | Informative |
| `dev_out_of_buffer` | The number of times the device owned queue had not enough buffers allocated. | Error |

##### Full List of Counters

```
# ethtool -S eth5

NIC statistics:
rx_packets: 10
rx_bytes: 3420
tx_packets: 18
tx_bytes: 1296
tx_tso_packets: 0
tx_tso_bytes: 0
tx_tso_inner_packets: 0
tx_tso_inner_bytes: 0
tx_added_vlan_packets: 0
tx_nop: 0
rx_lro_packets: 0
rx_lro_bytes: 0
rx_ecn_mark: 0
rx_removed_vlan_packets: 0
rx_csum_unnecessary: 0
rx_csum_none: 0
rx_csum_complete: 10
rx_csum_unnecessary_inner: 0
rx_xdp_drop: 0
rx_xdp_redirect: 0
rx_xdp_tx_xmit: 0
rx_xdp_tx_full: 0
rx_xdp_tx_err: 0
rx_xdp_tx_cqe: 0
tx_csum_none: 18
tx_csum_partial: 0
tx_csum_partial_inner: 0
tx_queue_stopped: 0
tx_queue_dropped: 0
tx_xmit_more: 0
tx_recover: 0
tx_cqes: 18
tx_queue_wake: 0
tx_udp_seg_rem: 0
tx_cqe_err: 0
tx_xdp_xmit: 0
tx_xdp_full: 0
tx_xdp_err: 0
tx_xdp_cqes: 0
rx_wqe_err: 0
rx_mpwqe_filler_cqes: 0
rx_mpwqe_filler_strides: 0
rx_buff_alloc_err: 0
rx_cqe_compress_blks: 0
rx_cqe_compress_pkts: 0
rx_page_reuse: 0
rx_cache_reuse: 0
rx_cache_full: 0
rx_cache_empty: 2688
rx_cache_busy: 0
rx_cache_waive: 0
rx_congst_umr: 0
rx_arfs_err: 0
ch_events: 75
ch_poll: 75
ch_arm: 75
ch_aff_change: 0
ch_eq_rearm: 0
rx_out_of_buffer: 0
rx_if_down_packets: 15
rx_steer_missed_packets: 0
rx_vport_unicast_packets: 0
rx_vport_unicast_bytes: 0
tx_vport_unicast_packets: 0
tx_vport_unicast_bytes: 0
rx_vport_multicast_packets: 2
rx_vport_multicast_bytes: 172
tx_vport_multicast_packets: 12
tx_vport_multicast_bytes: 936
rx_vport_broadcast_packets: 37
rx_vport_broadcast_bytes: 9270
tx_vport_broadcast_packets: 6
tx_vport_broadcast_bytes: 360
rx_vport_rdma_unicast_packets: 0
rx_vport_rdma_unicast_bytes: 0
tx_vport_rdma_unicast_packets: 0
tx_vport_rdma_unicast_bytes: 0
rx_vport_rdma_multicast_packets: 0
rx_vport_rdma_multicast_bytes: 0
tx_vport_rdma_multicast_packets: 0
tx_vport_rdma_multicast_bytes: 0
tx_packets_phy: 0
rx_packets_phy: 0
rx_crc_errors_phy: 0
tx_bytes_phy: 0
rx_bytes_phy: 0
tx_multicast_phy: 0
tx_broadcast_phy: 0
rx_multicast_phy: 0
rx_broadcast_phy: 0
rx_in_range_len_errors_phy: 0
rx_out_of_range_len_phy: 0
rx_oversize_pkts_phy: 0
rx_symbol_err_phy: 0
tx_mac_control_phy: 0
rx_mac_control_phy: 0
rx_unsupported_op_phy: 0
rx_pause_ctrl_phy: 0
tx_pause_ctrl_phy: 0
rx_discards_phy: 0
tx_discards_phy: 0
tx_errors_phy: 0
rx_undersize_pkts_phy: 0
rx_fragments_phy: 0
rx_jabbers_phy: 0
rx_64_bytes_phy: 0
rx_65_to_127_bytes_phy: 0
rx_128_to_255_bytes_phy: 0
rx_256_to_511_bytes_phy: 0
rx_512_to_1023_bytes_phy: 0
rx_1024_to_1518_bytes_phy: 0
rx_1519_to_2047_bytes_phy: 0
rx_2048_to_4095_bytes_phy: 0
rx_4096_to_8191_bytes_phy: 0
rx_8192_to_10239_bytes_phy: 0
link_down_events_phy: 0
rx_prio0_bytes: 0
rx_prio0_packets: 0
tx_prio0_bytes: 0
tx_prio0_packets: 0
rx_prio1_bytes: 0
rx_prio1_packets: 0
tx_prio1_bytes: 0
tx_prio1_packets: 0
rx_prio2_bytes: 0
rx_prio2_packets: 0
tx_prio2_bytes: 0
tx_prio2_packets: 0
rx_prio3_bytes: 0
rx_prio3_packets: 0
tx_prio3_bytes: 0
tx_prio3_packets: 0
rx_prio4_bytes: 0
rx_prio4_packets: 0
tx_prio4_bytes: 0
tx_prio4_packets: 0
rx_prio5_bytes: 0
rx_prio5_packets: 0
tx_prio5_bytes: 0
tx_prio5_packets: 0
rx_prio6_bytes: 0
rx_prio6_packets: 0
tx_prio6_bytes: 0
tx_prio6_packets: 0
rx_prio7_bytes: 0
rx_prio7_packets: 0
tx_prio7_bytes: 0
tx_prio7_packets: 0
module_unplug: 0
module_bus_stuck: 0
module_high_temp: 0
module_bad_shorted: 0
ch0_events: 9
ch0_poll: 9
ch0_arm: 9
ch0_aff_change: 0
ch0_eq_rearm: 0
ch1_events: 23
ch1_poll: 23
ch1_arm: 23
ch1_aff_change: 0
ch1_eq_rearm: 0
ch2_events: 8
ch2_poll: 8
ch2_arm: 8
ch2_aff_change: 0
ch2_eq_rearm: 0
ch3_events: 19
ch3_poll: 19
ch3_arm: 19
ch3_aff_change: 0
ch3_eq_rearm: 0
ch4_events: 8
ch4_poll: 8
ch4_arm: 8
ch4_aff_change: 0
ch4_eq_rearm: 0
ch5_events: 8
ch5_poll: 8
ch5_arm: 8
ch5_aff_change: 0
ch5_eq_rearm: 0
rx0_packets: 0
rx0_bytes: 0
rx0_csum_complete: 0
rx0_csum_unnecessary: 0
rx0_csum_unnecessary_inner: 0
rx0_csum_none: 0
rx0_xdp_drop: 0
rx0_xdp_redirect: 0
rx0_lro_packets: 0
rx0_lro_bytes: 0
rx0_ecn_mark: 0
rx0_removed_vlan_packets: 0
rx0_wqe_err: 0
rx0_mpwqe_filler_cqes: 0
rx0_mpwqe_filler_strides: 0
rx0_buff_alloc_err: 0
rx0_cqe_compress_blks: 0
rx0_cqe_compress_pkts: 0
rx0_page_reuse: 0
rx0_cache_reuse: 0
rx0_cache_full: 0
rx0_cache_empty: 448
rx0_cache_busy: 0
rx0_cache_waive: 0
rx0_congst_umr: 0
rx0_arfs_err: 0
rx0_xdp_tx_xmit: 0
rx0_xdp_tx_full: 0
rx0_xdp_tx_err: 0
rx0_xdp_tx_cqes: 0
rx1_packets: 10
rx1_bytes: 3420
rx1_csum_complete: 10
rx1_csum_unnecessary: 0
rx1_csum_unnecessary_inner: 0
rx1_csum_none: 0
rx1_xdp_drop: 0
rx1_xdp_redirect: 0
rx1_lro_packets: 0
rx1_lro_bytes: 0
rx1_ecn_mark: 0
rx1_removed_vlan_packets: 0
rx1_wqe_err: 0
rx1_mpwqe_filler_cqes: 0
rx1_mpwqe_filler_strides: 0
rx1_buff_alloc_err: 0
rx1_cqe_compress_blks: 0
rx1_cqe_compress_pkts: 0
rx1_page_reuse: 0
rx1_cache_reuse: 0
rx1_cache_full: 0
rx1_cache_empty: 448
rx1_cache_busy: 0
rx1_cache_waive: 0
rx1_congst_umr: 0
rx1_arfs_err: 0
rx1_xdp_tx_xmit: 0
rx1_xdp_tx_full: 0
rx1_xdp_tx_err: 0
rx1_xdp_tx_cqes: 0
rx2_packets: 0
rx2_bytes: 0
rx2_csum_complete: 0
rx2_csum_unnecessary: 0
rx2_csum_unnecessary_inner: 0
rx2_csum_none: 0
rx2_xdp_drop: 0
rx2_xdp_redirect: 0
rx2_lro_packets: 0
rx2_lro_bytes: 0
rx2_ecn_mark: 0
rx2_removed_vlan_packets: 0
rx2_wqe_err: 0
rx2_mpwqe_filler_cqes: 0
rx2_mpwqe_filler_strides: 0
rx2_buff_alloc_err: 0
rx2_cqe_compress_blks: 0
rx2_cqe_compress_pkts: 0
rx2_page_reuse: 0
rx2_cache_reuse: 0
rx2_cache_full: 0
rx2_cache_empty: 448
rx2_cache_busy: 0
rx2_cache_waive: 0
rx2_congst_umr: 0
rx2_arfs_err: 0
rx2_xdp_tx_xmit: 0
rx2_xdp_tx_full: 0
rx2_xdp_tx_err: 0
rx2_xdp_tx_cqes: 0
...
tx0_packets: 1
tx0_bytes: 60
tx0_tso_packets: 0
tx0_tso_bytes: 0
tx0_tso_inner_packets: 0
tx0_tso_inner_bytes: 0
tx0_csum_partial: 0
tx0_csum_partial_inner: 0
tx0_added_vlan_packets: 0
tx0_nop: 0
tx0_csum_none: 1
tx0_stopped: 0
tx0_dropped: 0
tx0_xmit_more: 0
tx0_recover: 0
tx0_cqes: 1
tx0_wake: 0
tx0_cqe_err: 0
tx1_packets: 5
tx1_bytes: 300
tx1_tso_packets: 0
tx1_tso_bytes: 0
tx1_tso_inner_packets: 0
tx1_tso_inner_bytes: 0
tx1_csum_partial: 0
tx1_csum_partial_inner: 0
tx1_added_vlan_packets: 0
tx1_nop: 0
tx1_csum_none: 5
tx1_stopped: 0
tx1_dropped: 0
tx1_xmit_more: 0
tx1_recover: 0
tx1_cqes: 5
tx1_wake: 0
tx1_cqe_err: 0
tx2_packets: 0
tx2_bytes: 0
tx2_tso_packets: 0
tx2_tso_bytes: 0
tx2_tso_inner_packets: 0
tx2_tso_inner_bytes: 0
tx2_csum_partial: 0
tx2_csum_partial_inner: 0
tx2_added_vlan_packets: 0
tx2_nop: 0
tx2_csum_none: 0
tx2_stopped: 0
tx2_dropped: 0
tx2_xmit_more: 0
tx2_recover: 0
tx2_cqes: 0
tx2_wake: 0
tx2_cqe_err: 0
...
```

#### Network Interfaces

`ifconfig` collects network interface data. To enable, set:

```
enable-provider=ifconfig
```

If the Prometheus endpoint is enabled and autodetection of fset indexes is disabled, add the following configuration to cache every collected network interface and arrange the index according to their names:

```
prometheus-fset-indexes=name
```

Metrices are collected for each network interface as follows:

```
name
rx_packets
tx_packets
rx_bytes
tx_bytes
rx_errors
tx_errors
rx_dropped
tx_dropped
multicast
collisions
rx_length_errors
rx_over_errors
rx_crc_errors
rx_frame_errors
rx_fifo_errors
rx_missed_errors
tx_aborted_errors
tx_carrier_errors
tx_fifo_errors
tx_heartbeat_errors
tx_window_errors
rx_compressed
tx_compressed
rx_nohandler
```

#### vNIC Provider

To enable the virtual NIC counters provider:

```
enable-provider=vnic
```

Counters are provided for all the valid Ethernet devices in the `devlink dev` output.

Counters are retrieved using `devlink health diagnose <device_name> reporter vnic`.

The exact list of counters depends on the driver version.

The following is an example of a counter list:

```
total_error_queues
send_queue_priority_update_flow
comp_eq_overrun
async_eq_overrun
cq_overrun
invalid_command
quota_exceeded_command
generated_pkt_steering_fail
handled_pkt_steering_fail
```

#### PPCC_ETH Provider

The `ppcc_eth` provider collects Programmable Congestion Control (PCC) telemetry from supported Ethernet RDMA devices through the DOCA Telemetry PCC API over fwctl. It is the default PPCC provider.

> **Info:** Starting with DTS 1.27, the MFT/MST implementation is available as `ppcc_eth_legacy`. Its prerequisites and options are described in earlier DTS documentation.

The provider reads counters exposed by PCC algorithms currently loaded and enabled in the device's algorithm slots. The available algorithms and counters depend on the device firmware and PCC configuration. DTS does not define or configure the PCC algorithms.

##### Prerequisites

Ensure `/dev/infiniband/` and `/dev/fwctl/` are available inside the DTS container. For Docker, pass them using `--device`. The supplied Kubernetes manifests also expose the corresponding sysfs paths. Privileged mode is not required.

##### Configuration

To enable the provider:

```
enable-provider=ppcc_eth
```

The provider automatically discovers supported Ethernet RDMA devices. To restrict collection, set `ppcc_eth_devices` to a comma-separated list. HCA names are preferred; MST names are also accepted and are translated to HCA names when a mapping is available.

```
ppcc_eth_devices=mlx5_0,mlx5_1
```

By default, the `device_name` field in emitted events uses the HCA name, such as `mlx5_0`. For compatibility with dashboards that use MST names, set:

```
ppcc_eth_device_name_type=mst
```

The provider collects every usable algorithm slot unless `ppcc_algo_slot` restricts collection to one slot:

```
ppcc_algo_slot=1
```

On multi-PF devices, DTS shares collection across sibling PFs by default so that only the leader emits PPCC events. This can be disabled with:

```
ppcc_eth_pf_sibling_sharing=false
```

Devices or algorithm slots that expose no usable counters are ignored. If no supported devices remain, the provider is disabled.

##### Counter Groups and Histograms

Some PCC algorithms expose multiple counter groups for the same algorithm slot, including application-aware counter sets.

DTS discovers and collects the supported groups. Every PPCC counter event includes `counter_group` as an index. When the device or installed DOCA library does not support counter groups, DTS emits only the default group with `counter_group=0`. Collection of additional groups is enabled by default.

Each additional group requires another PCC read for each algorithm slot during every collection cycle. To collect only the default group, set:

```
ppcc_eth_counter_groups=false
```

The `counter_group` index remains present and is set to `0` when additional groups are disabled. Queries and dashboards must include `counter_group` when more than one group can be emitted. When a PCC algorithm exposes histograms, DTS exports them as histogram metrics. Histogram availability, names, and bins depend on the loaded algorithm and firmware.

### GPU & Performance Providers

This category focuses on the computational health and utilization of the system's processing units. These providers collect vital performance, thermal, and architectural metrics directly from NVIDIA GPUs and BlueField Arm cores.

#### NVIDIA System Management Interface

The `nvidia-smi` provider collects GPU and GPU process information provided by the NVIDIA system management interface.

This provider is supported only on hosts with installed GPUs. All GPU cards supported by `nvidia-smi` are supported by this provider.

The counter list is GPU dependent. Additionally, per-process information is collected for the first 20 (by default) `nvidia_smi_max_processes` processes.

Counters can be either collected as string data "as is" in `nvidia-smi` or converted to numbers when `nvsmi_with_numeric_fields` is set.

To enable `nvidia-smi` provider and change parameters, set:

```
enable-provider=nvidia_smi

# Optional parameters:
#nvidia_smi_max_processes=20
#nvsmi_with_numeric_fields=1
```

#### NVIDIA Data Center GPU Manager

The `dcgm` provider collects GPU information provided by the NVIDIA data center GPU manager (DCGM) API.

This provider is supported only on hosts with installed GPUs, and requires running the `nv-hostengine` service (refer to [DCGM documentation](https://docs.nvidia.com/datacenter/dcgm/latest/index.html) for details).

DCGM counters are split into several groups by context:

- GPU – basic GPU information (always)
- COMMON – common fields that can be collected from all devices
- PROF – profiling fields
- ECC – ECC errors
- NVLINK / NVSWITCH / VGPU – fields depending on the device type

To enable DCGM provider and counter groups, set:

```
enable-provider=dcgm

dcgm_events_enable_common_fields=1
#dcgm_events_enable_prof_fields=0
#dcgm_events_enable_ecc_fields=0
#dcgm_events_enable_nvlink_fields=0
#dcgm_events_enable_nvswitch_fields=0
#dcgm_events_enable_vgpu_fields=0
```

#### BlueField Performance

The `bfperf` provider collects calculated performance counters of BlueField Arm cores. It requires the executable `bfperf_pmc`, which is integrated in the DOCA BFB bundle of BlueField-3, as well as an active [DPE](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-DOCA-Privileged-Executor).

To enable BlueField performance provider, set:

```
enable-provider=bfperf
```

When running, the `bfperf` provider is expected to recurrently reset the counters of the `sysfs.hwmon` component. Consider disabling it if `bfperf` is enabled.

### Infrastructure Providers

Providers in this category monitor advanced protocols and broader data center infrastructure components. They capture deep diagnostic data, RDMA traffic events, and operational metrics for complex storage backends like NFS and Lustre.

#### Storage Provider

The Storage Provider collects and reports storage-related metrics for NFS mounts, local block devices, and Lustre filesystems.

To enable the provider, add the following to your configuration file:

```
enable-provider=storage
```

If no specific provider options are configured, the provider will automatically collect metrics from all available volumes across all types (NFS, local storage, and Lustre).

##### Platform-specific Requirements

###### BlueField (DPU)

When running the telemetry service on a BlueField DPU via kubelet, you must add `hostPID: true` and `hostIPC: true` to the pod spec. This ensures the storage provider can access host resources correctly.

###### Lustre Support (All Platforms)

The provider reads Lustre client states from the `llite` directory. You must mount the host Lustre `llite` path into the container (e.g., `/sys/kernel/debug/lustre/llite` -> `/sys/kernel/debug/lustre/llite`). For Lustre client versions below 2.10, the path resides under `/proc/fs/lustre/llite/`.

##### Storage Provider Configuration Options

| **Option** | **Description** |
|---|---|
| `storage-nfs-volumes` | The NFS volumes to monitor. Accepts `all`, a comma-separated list (e.g., `vol1,vol2`), or leave empty to disable NFS. |
| `storage-devices` | The local block devices to monitor. Accepts `all` or a comma-separated list. |
| `storage-lustre-volumes` | The Lustre volumes to monitor. Accepts `all` or a comma-separated list. (Requires Lustre `llite` mount). |
| `storage-lustre-llite-dir` | The path to the Lustre `llite` directory inside the container. Default: `/sys/kernel/debug/lustre/llite`. |

##### Metrics by Type

Metrics are exposed under a Mounts base scope, with each volume or device appearing as its own scope.

###### NFS Metrics

Tracks App Read/Write (bytes), Driver Read/Write (bytes/sec), Operations (32 NFS ops including lookup, read, write, create), and RPC queue/RTT/exe times (seconds).

| **Counter** | **Type** | **Unit** |
|---|---|---|
| App Read | uint64 | bytes |
| App Write | uint64 | bytes |
| Driver Read | uint64 | bytes/sec |
| Driver Write | uint64 | bytes/sec |
| Operations (32 NFS ops: lookup, read, write, create, remove, etc.) | uint64 array | — |
| Read RPC queue | double | seconds |
| Read RPC RTT | double | seconds |
| Read RPC exe | double | seconds |
| Write RPC queue | double | seconds |
| Write RPC RTT | double | seconds |
| Write RPC exe | double | seconds |

###### Lustre Metrics

Tracks Read/Write (bytes), Page Faults (count), Operations (16 Lustre ops), and Latency for Read/Write/Open/Close (seconds).

| **Counter** | **Type** | **Unit** |
|---|---|---|
| Read | uint64 | bytes |
| Write | uint64 | bytes |
| Operations (16 Lustre ops: read_bytes, write_bytes, open, close, etc.) | uint64 array | — |
| Page Faults | uint64 | count |
| Read Latency | double | seconds |
| Write Latency | double | seconds |
| Open Latency | double | seconds |
| Close Latency | double | seconds |

###### Local Devices Metrics

Tracks Read/Write (bytes/sec) for Physical Device IO (PCIe NVMe), NVMe-oF, partitions, and RAID.

| **Counter** | **Type** | **Unit** |
|---|---|---|
| Read | uint64 | bytes/sec |
| Write | uint64 | bytes/sec |

#### Amber Provider

The Amber provider collects amBER telemetry for supported InfiniBand and Ethernet devices. DTS uses the in-process MFT SDK backend by default and falls back to the legacy `mlxlink_ext` backend when the SDK cannot be used. The fallback is logged because the two backends produce different event shapes.  
  
To enable provider set:

```
enable-provider=amber
```

##### Prerequisites

The `/dev/fwctl` should be mounted.  
The SDK implementation requires `libmft_sdk.so` from MFT SDK 4.38 or later, available with DOCA 3.6 or later.

> **Info:** Starting with DTS 1.27 the default implementation is SDK-based. The legacy mode dependencies are explained in the previous versions of DTS documentation.

##### SDK-Based Configuration

The SDK-based implementation is selected by default:

```
amber_use_sdk=1
amber_devices=mt41692_pciconf0,mt41692_pciconf0.1
amber_update_interval_sec=30
amber_labels=Device_FW_Version,MAC_Address
amber_max_errors=10
amber_stop_collecting_on_command_error=true
amber_use_fwctl_device=1
```

`amber_devices` defaults to all discovered devices. `amber_labels` limits the string fields exported as labels; set it to `none` to omit string fields.

##### Legacy `mlxlink_ext` Configuration

The previous MFT command-based implementation and its prerequisites are described in earlier DTS documentation. Select it with:

```
amber_use_sdk=0
amber_mlxlink_as_service=1
```

The legacy implementation also prefers fwctl access. To force MST device access when MST is available, additionally set:

```
amber_use_fwctl_device=0
```

#### Diagnostic Data

Diagnostic data is comprised of two providers which gather diagnostic data counters from network interface cards (NICs). These providers support the same counters (as defined in a [YAML file](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Diagnostic-Data-YAML-File)), but they differ in usage and collection frequency:

- [Low frequency provider](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Diagnostic-Data-Low-Frequency) is defined in `dts_config.ini` and is controlled by DTS collection loop.
- [High frequency provider](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Diagnostic-Data-High-Frequency) is expected to run ad-hoc remotely (via REST API) or from `clx_ad_hoc_runner_config.ini` , and operates in a distinct flow for a limited duration.

Both providers get the counter set from a YAML file - see below.

##### Prerequisites

- Firmware version 28.43.1000 onwards for ConnectX-7 or 32.43.1000 onwards for BlueField-3.

- `fwctl` driver should be installed and loaded (see instructions in [NVIDIA MLNX_OFED Documentation v24.07-0.6.1.0](https://docs.nvidia.com/networking/display/mlnxofedv24070610/changes+and+new+features#:~:text=user/system%20QPs.-,fwctl%20Subsystem,-%5BBeta%5D%20fwctl) for doca version < 3.1, or see instructions in [DOCA-Telemetry-Diag](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-diag) for doca version >= 3.1), which is packaged in doca-ofed [profile](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-profiles). Ensure that `fwctl` and `mlx5_fwctl` drivers are loaded with:

    ```
    lsmod | grep fwctl
    ```

At least one `/dev/fwctl/fwctl*` device node must also be accessible inside the DTS container. Verify with:

```
ls -l /dev/fwctl/fwctl*
```

If no device node is visible, expose `/dev/fwctl` to the container.

##### Diagnostic Data Low Frequency

To enable the diagnostic data low frequency provider, set in `dts_config.ini`:

```
enable-provider=diagnostic_data_low_freq
```

Configure the counter set YAML file (all default files are available in the mounted folder host `/opt/mellanox/doca/services/telemetry/config/diagnostic_data_configs`).

If there is no such folder, you must update the config folder by running `telemetry-init.sh`. See "[DTS Deployment](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-DTS-Configuration)" section for information.

```
diagnostic-data-yml-file=/config/diagnostic_data_configs/all-single-port.yml
```

To configure the diagnostic data timestamp collection type, set the following:

```
diagnostic-data-timestamp-collection-type=<method>
```

Where `<method>` can be one of the following:

- `no_counters` – Do not collect timestamp counters. This is the default method.
- `start_and_end` – Collect sample start and end timestamps
- `per_counter` – Collect every counter collection timestamp

To configure the clock firmware should use when collecting timestamps, set the following:

```
diagnostic-data-timestamp-source=<clock>
```

Where `<clock>` can be one of the following:

- `RTC` – Real-time clock (default clock used)
- `FRC` – Free-running clock

##### Diagnostic Data High Frequency

The Diagnostic Data High Frequency provider supports higher sampling frequencies with sub-millisecond resolution, enabling detailed and precise telemetry collection. This provider is intended for ad-hoc, short-term use because of the high data volume, unlike standard DTS providers configured in `/opt/mellanox/doca/services/telemetry/config/dts_config.ini`.

While the standard DTS flow functions as an endless collect-export loop, High Frequency Telemetry (HFT) operates as an external flow triggered by an [HFT HTTP API](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-HFT-HTTP-API) or by [HFT configuration file](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-HFT-Configuration-File).

##### Providers Compatibility

Both low and high frequency providers can run concurrently. The low frequency provider samples at the DTS standard frequency (defined in `dts_config.ini`), and the high frequency provider samples counters based on the HFT configuration file (`clx_ad_hoc_runner_config.ini`).

To allow both providers to run concurrently, verify that the counters, the timestamp collection type, and the timestamp collection source are identical. Otherwise, when the high frequency provider starts sampling, the low frequency provider hangs until the end of the HFT session.

##### HFT HTTP API

The HFT HTTP API allows to start and stop remotely high frequency sampling sessions at scale on devices running DTS, it also allows to get and delete the data as needed.

The API is disabled by default. To enable it, add the following parameter to DTS configuration file `/opt/mellanox/doca/services/telemetry/config/dts_config.ini`.

```
enable-http-api=true
```

The default port is 9117. To modify it, set the `http-port` option with the desired port number.

The general expected API usage is:

1. Start an HFT ad hoc collection, wait for it to stop or manually stop it. By default, the collected telemetry is stored locally to binary files in the filesystem.

2. Get the binary data files. The binary data can be read using the `/opt/mellanox/collectx/bin/clx_read` app, packaged in `collectx-clxapidev`, a DOCA dependency package.

3. Delete the collection from DTS host. In any case, DTS runs a configurable retention policy for the collected data files which can be overriden in `dts_config.ini`:

    ```
    # by size - set the max size limit of the collection files in bytes. Default is 1GB
    ad-hoc-runner-max-size-bytes=1073741824
    # by time - set the max age of collection files in seconds. Default is 1 week
    ad-hoc-runner-max-age-seconds=604800
    # set the minimum time for collection files to exist. Default is 10 minutes
    ad-hoc-runner-min-age-seconds=600
    ```

###### Summary

| **Method** | **URL** | **Description** | **Query Parameters** | **Has Request Body** |
|---|---|---|---|---|
| `POST` | `/ad-hoc-collection/start` | Start an ad hoc collection session. Returns collection ID. | - | Yes |
| `POST` | `/ad-hoc-collection/stop` | Stop active ad hoc collection session | - | No |
| `POST` | `/ad-hoc-collection/hft-counterset` | Post an HFT counter set [YAML file](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Diagnostic-Data-YAML-File) | `filename` | Yes |
| `GET` | `/ad-hoc-collection` | Get compressed folder with collection data | `collection_id` , `delta` | No |
| `GET` | `/ad-hoc-collection/list` | List collection folders | - | No |
| `GET` | `/ad-hoc-collection/status` | Show status of collections | `collection_id` | No |
| `DELETE` | `/ad-hoc-collection` | Remove collection data permanently | `collection_id` | No |

Query parameters are key-value pairs appended to the URL using `?` and separated by `&`. Example: `/URL?key1=value1&key2=value2`.

Request body is a JSON object containing key-value pairs passed in the body of the request. Example: `{"key1": "value1", "key2": "value2"}`.

Response body is the JSON-formatted reply returned by the server. The Success Response section of each endpoint specifies the expected response format.

Status code:

- `200` indicates a successful request
- Other status codes indicate errors

###### POST /ad-hoc-collection/start

Start ad hoc collection.

###### Request Body

Without a request body, this call will trigger an HFT collection for 30 seconds, in resolution of 10K samples per second, and will write the telemetry to binary data files.

Request body is passed as JSON with key-value pairs. all JSON values must be of string type.

The following table describes supported parameters in the request body:

| **Key** | **Default Value** | **Description** |
|---|---|---|
| `sample-time-us` | `100000` | Sampling time in microseconds for SW iteration. one SW iteration collects all FW samples |
| `num-iterations` | `300` | Number of iterations |
| `start-time` | Current time | Start time for collection. UTC epoch timestamp (in microseconds) |
| `end-time` | Calculated based on `start-time`, `num-iterations`, and `sample-time-us` | End time for collection. UTC epoch timestamp (in microseconds) |
| `file-write` | `true` | Whether to write binary files |
| `busy-wait-sampling` | `false` | Whether to use busy wait sampling instead of sleep |
| `prometheus-endpoint` | - | Prometheus endpoint URL |
| `fluentbit-config-dir` | - | Fluentbit configuration directory |
| `open-telemetry-receiver` | - | OpenTelemetry receiver URL |
| `remote-write-receiver` | - | Prometheus Remote write receiver URL |
| `hft-counterset` | - | Counterset to use. Should be The filename provided to [/ad-hoc-collection/hft-counterset](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-POST-/ad-hoc-collection/hft-counterset). |
| `provider.diagnostic-data-num-samples` | `1000` | Number of diagnostic data samples (FW parameter) |
| `provider.diagnostic-data-sample-period-nsec` | `100000` | Sample period in nanoseconds (FW parameter) |
| `provider.diagnostic-data-yml-file` | `/config/diagnostic_data_configs/all-single-port.yml` | Configuration file path. Conflicts with hft-counterset |
| `provider.diagnostic-data-timestamp-collection-type` | `start_and_end` | Type of timestamp collection: [`no_counters`, `start_and_end`, `per_counter`] |
| `provider.diagnostic-data-timestamp-source` | `RTC` | Source for timestamps: [`RTC`, `FRC`] |

###### Success Response

```
{
  "status": "success",
  "message": "Collection created",
  "collection_id": 2
}
```

The `collection_id` parameter is generated automatically by this API and used in the [GET](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-GET-/ad-hoc-collection) and [DELETE](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-DELETE-/ad-hoc-collection) requests.

###### POST /ad-hoc-collection/stop

Stop active collection.

###### Success Response

```
{
  "status": "success",
  "message": "Collection stopped successfully"
}
```

###### POST /ad-hoc-collection/hft-counterset

Posts an HFT counterset that can later be used by the `POST /ad-hoc-collection/start` endpoint via the `hft-counterset` parameter.

Two methods are supported for posting a counterset to this endpoint:

- By providing a JSON payload
- By uploading a YAML file (using the format used by the diagnostic data high-frequency provider)

###### YAML File Request

The request is expected to be a [multipart/form-data](https://en.wikipedia.org/wiki/MIME#form-data) containing a valid counterset YAML file.

```
curl -X POST localhost:9117/ad-hoc-collection/hft-counterset?filename=my_cx7_hft_cset -F "file=@my_cx7_hft_cset.yml"
```

###### JSON Request

JSON of key-value strings pairs, keys are the counter names and the value is a string representation of the hexadecimal data ID of that counter.

For example, the following JSON contains two counters

```
curl -X POST localhost:9117/ad-hoc-collection/hft-counterset?filename=my_cx7_hft_cset -d '{"port_rx_bytes_0": "0x1020000100000000", "port_rx_packets_0": "0x1020000300000000"}'
```

###### Query Parameters

| **Parameter** | **Description** |
|---|---|
| filename | Name to assign to the requested counterset |

###### Success Response

```
{
  "status": "success",
  "message": "HFT counterset saved successfully",
  "filename": "my_cset_filename",
  "overriden": false
}
```

`overriden` is `true` if there was already a counterset with this name and it was replaced.

###### GET /ad-hoc-collection

This request is feasible for collections that were made with `file-write: true` and were not removed from the system (by [DELETE /ad-hoc-collection](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-DELETE-/ad-hoc-collection) or the[retention policy](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-HFT-HTTP-API)).

###### Query Parameters

| **Parameter** | **Description** |
|---|---|
| `collection_id` | Required collection ID |
| `delta` | When `delta=true`, the response contains only the delta—that is, the difference in data files written since the previous call with `delta=true`, using the same `collection_id` and `X-Client-ID` header. This option is applicable only when a collection is in progress. The data schema is provided in the first call with `delta=true` and remains consistent across subsequent delta requests. |

###### Success Response

Content of `tar.gz` file. when extracted, a `collection_data` folder should appear in the working directory. Example with bash:

```
$ curl -s localhost:9117/ad-hoc-collection?collection_id=2 -o response.tar.gz
$ tar xf response.tar.gz
$ tree collection_data
collection_data/
├── 2025
│   └── 0401
│       └── c-237-169-100-103
│           ├── diagnostic_data_1743529761189538.bin
│           ├── diagnostic_data_1743529761802460.bin
│           ├── diagnostic_data_1743529762402948.bin
│           ├── diagnostic_data_1743529763003488.bin
│           ├── diagnostic_data_1743529763604078.bin
│           ├── diagnostic_data_1743529764204606.bin
│           ├── diagnostic_data_1743529764805022.bin
│           ├── diagnostic_data_1743529765405535.bin
│           └── diagnostic_data_1743529766005931.bin
└── schema
    └── schema_c4d0317ee6cecbab995bfbcc237c76b2.json
```

Example with `delta=true`:

```
$ curl -s -H "X-Client-ID: my_app" "localhost:9117/ad-hoc-collection?collection_id=3&delta=true" -o response1.tar.gz
$ curl -s -H "X-Client-ID: my_app" "localhost:9117/ad-hoc-collection?collection_id=3&delta=true" -o response2.tar.gz
$ curl -s -H "X-Client-ID: my_app" "localhost:9117/ad-hoc-collection?collection_id=3&delta=true" -o response3.tar.gz
$ tar xf response1.tar.gz
$ tar xf response2.tar.gz
$ tar xf response3.tar.gz
$ tree collection_data/
collection_data/
├── 2025
│   └── 0709
│       └── swx-ray02
│           ├── diagnostic_data_1752050796207691.bin
│           ├── diagnostic_data_1752050796512800.bin
│           ├── diagnostic_data_1752050796949445.bin
│           ├── diagnostic_data_1752050797235709.bin
│           ├── diagnostic_data_1752050797524730.bin
│           └── diagnostic_data_1752050797826312.bin
└── schema
    └── schema_300a8aceac1d63c968ae837f366c9db4.json
```

###### GET /ad-hoc-collection/list

List the collections available on the file system, to be gathered by [GET /ad-hoc-collection](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-GET-/ad-hoc-collection).

###### Success Response

```
{
  "status": "success",
  "num_collections": 3,
  "collection_ids": [1,2,3]
}
```

###### DELETE /ad-hoc-collection

Delete data of an ad-hoc collection. Note that in addition to this API there is a configurable [retention policy](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-HFT-HTTP-API).

###### Query Parameters

| **Parameter** | **Description** | **Notes** |
|---|---|---|
| `collection_id` | The collection ID to delete | 0 means delete all |

###### Success Response

```
{
  "status": "success",
  "message": "Collection removed"
}
```

##### HFT Configuration File

The configuration file is mounted to DTS container, the host path is `/opt/mellanox/doca/services/telemetry/config/clx_ad_hoc_runner_config.ini`

This configuration file specifies the HFT session's timing parameters, provider settings, and export configurations. HFT allows data export to endpoints or protocols distinct from those used in the standard DTS collection loop. The DTS configuration references the HFT configuration file as an "ad hoc runner," enabling DTS to monitor its status via the following directive:

```
ad-hoc-runner-file=/config/clx_ad_hoc_runner_config.ini
```

The HFT configuration file serves as both the trigger and definition for HFT sessions. Modifying the file stops the current session and applies the new configuration for the next session. Deleting the file stops any pending HFT sessions entirely.

###### HFT File Parameters

This table provides the details of the HFT parameters. Refer to section "[HFT Configuration File Example](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-HFT-Configuration-File-Example)" for more helpful tips.

| **Option** | **Description** |
|---|---|
| `start-time` | HFT session start time. If not used, the session starts immediately. UTC epoch timestamp (in microseconds) or human readable format: HH:MM:SS / HH:MM |
| `end-time` | HFT session end time. Ignored if `start-time` is missing. If not used, `end-time` is calculated using `num-iterations`. UTC epoch timestamp (in microseconds). or human readable format: HH:MM:SS / HH:MM |
| `num-iterations` | Number of iterations. If not used, `start-time` and `end-time` are required, and the number of iterations is calculated |
| `sample-time-us` | Time interval between iterations (in microseconds). Used with `num-iterations` or `start-time`/`end-time` to determine session length. distinct from `provider.diagnostic-data-sample-period-nsec`, which controls firmware sampling within each iteration |
| `provider` | Provider to use. Should be `diagnostic_data_high_freq` |
| `file-write` | Whether to write collected telemetry to files. If enabled, could potentially write several MB of data every second |
| `data-root` | Root folder for file writing. Ignored if `file-write=false` |
| `open-telemetry-receiver` | Enables export to specified open telemetry receiver |
| `remote-write-receiver` | Enables export to specified open telemetry receiver |
| `fluentbit-config-dir` | Enables export to fluent-bit receivers. By default the folder is the same fluent bit configs folder used by DTS. Users can specify different folder, as long as it is available in DTS container, according to container volumes |
| `prometheus-endpoint` | Enables in process HTTP server with data cache in prometheus, json and csv format. This is not recommended for HFT data collection due to high update rate of the data cache |
| `busy-wait-sampling` | Set busy wait between iterations (instead of sleep, which is less accurate). |
| `provider.diagnostic-data-num-samples` | Number of samples to collect in one iteration. Affects the buffer used by the firmware for diagnostic data. |
| `provider.diagnostic-data-sample-period-nsec` | Sample period between samples (in nanoseconds). This option specifies the sample interval per iteration, as the provider collects N samples during each iteration |
| `provider.diagnostic-data-yml-file` | The diagnostic data counters YAML file to use |
| `provider.diagnostic-data-timestamp-collection-type` | `no_counters`, `start_and_end`, or `per_counter`. Same option as in low frequency provider |
| `provider.diagnostic-data-timestamp-source` | `RTC` or `FRC`. Same option as in low frequency provider |

###### HFT Configuration File Example

```
## DTS configuration file for ad-hoc high frequency collection
## When modified, the file is parsed and applied.
## Note that the folders path is the container path, not the host path.

## Each section defines a collection. A file may have several sections, each one defines a high frequency collection.
## Section names must be unique and will be used as collection name by clx.
[collection-session]

### Time between samples in microseconds
sample-time-us=100000

### Start time of high frequency collection. Can be in the format HH:MM:SS or HH:MM or as epoch timestamp in microseconds
### Note - in container, the time is in UTC
start-time=18:00:00

### End time of high frequency collection. Can be in the format HH:MM:SS or HH:MM or as epoch timestamp in microseconds
### Note - in container, the time is in UTC
end-time=18:01:00
### Alternatively, you can set the number of iterations. This and start_time field will determine the end time
#num-iterations=300

### Data provider to use
provider=diagnostic_data_high_freq

### Write data to file system. Could potentially fill up the disk
file-write=false

### Root directory to store the data
# Ignored if file-write is set to false
data-root=/data

### Enable busy wait between iterations, for a more accurate sample time (default is false)
#busy-wait-sampling=true

### Set prometheus endpoint to enable http endpoint
#prometheus-endpoint=http://0.0.0.0:9112

### Set fluentbit config dir to enable fluentbit export
#fluentbit-config-dir=/config/fluent_bit_configs

### Set open telemetry receiver to enable open telemetry export
#open-telemetry-receiver=http://0.0.0.0:9502/v1/metrics

### Set remote write receiver to enable remote write export
#remote-write-receiver=http://0.0.0.0:9090/api/v1/write

### Provider specific parameters. Format is 'provider.$KEY=$VALUE'.
### The options below are specific to the diagnostic data high frequency provider

# Number of samples to collect on each iteration
provider.diagnostic-data-num-samples=1000

# The time period (in nanoseconds) between samples
provider.diagnostic-data-sample-period-nsec=100000

# The YAML file with the configuration for the diagnostic data provider
provider.diagnostic-data-yml-file=/config/diagnostic_data_configs/all-single-port.yml

# Diagnostic Data timestamp collection type. Options are ['no_counters', 'start_and_end', 'per_counter']. default: 'no_counters'
#provider.diagnostic-data-timestamp-collection-type=start_and_end

# Diagnostic Data timestamp source. Options are ['RTC', 'FRC']. default: 'RTC'
#provider.diagnostic-data-timestamp-source=FRC
```

##### Diagnostic Data YAML File

For compatibility with other related tools, the counter set is defined in YAML format.

There are 4 YAML files within a DTS container (one per permutation of BlueField-3 and ConnectX-7 with dual or single ports). The path to the YAMLs folder is `/opt/mellanox/doca/services/telemetry/config/diagnostic_data_configs` which is mounted to `/config/diagnostic_data_configs`.

By default, YAML files include a counter set that is not device-specific. This implies that the same counter set is utilized across all devices by default.

To target specific devices, set `device` (or its alias `devices`) to a comma-separated list of RDMA device names or full PCI BDFs. One YAML file can target multiple devices. If the field is omitted from a single YAML file, the counter list is applied to all available physical devices. Use `diagnostic-data-yml-dir` when different devices require different counter sets; each file in that directory must specify its target devices. This folder should be available to the container under `/opt/mellanox/doca/services/telemetry/config`.

The following list describes the expected entries in the YAML file:

- `counters` – sequence of counters to collect
    - `id` – counter data ID
    - `desc` – counter description (optional)
    - `unit` – name of unit to collect from (optional)
    - `name` – name of counter to use (optional). If not specified, the generated name is based on the counter description. Otherwise, it is based on the data ID.
    - `labels` - Mapping of counter-specific labels (optional)
- `device` or `devices` – comma-separated RDMA device names or full PCI BDFs, for example `mlx5_0,mlx5_2` or `0000:03:00.0,0000:17:00.0` (optional).

Unlike port counters, ASIC temperature counters are indexed by sensor. The counter name uses `s0` for sensor 0. The YAML file `asic-sensors.yml` can be used for ASIC temperature collection.

Do not name it with a trailing _&lt;digit>, for example: mtmp_sensor_temperature_0 , as a trailing _&lt;digit> is parsed as a port index by the Diagnostic Data provider. Use `_s0`, `_s1`, and so on for ASIC sensor names. To collect another ASIC temperature sensor, change both the sensor index in the counter ID and the name suffix:

```
counters:
  - id: 0x11A0000400000000
    name: mtmp_sensor_temperature_s0
  - id: 0x11A0000400000001
    name: mtmp_sensor_temperature_s1
```

Example of using per counter `labels`:

```
counters:
  - id: 0x1160000b00000000
    name: pcie_link_latency_total_read_ns
    labels:
      dpn: "0,0,0"
```

###### YAML File Example

The following is the content of the `all-dual-port.yml` file provided by DTS:

```
counters:
  - id: 0x1020000100000000
    name: port_rx_bytes_0
  - id: 0x1020000100000001
    name: port_rx_bytes_1
  - id: 0x1020000300000000
    name: port_rx_packets_0
  - id: 0x1020000300000001
    name: port_rx_packets_1
  - id: 0x1140000100000000
    name: port_tx_bytes_0
  - id: 0x1140000100000001
    name: port_tx_bytes_1
  - id: 0x1140000300000000
    name: port_tx_packets_0
  - id: 0x1140000300000001
    name: port_tx_packets_1
  - id: 0x1100000100000000
    name: port_tx_transport_cnp_sent_packets_0
  - id: 0x1100000100000001
    name: port_tx_transport_cnp_sent_packets_1
  - id: 0x1080000500000000
    name: port_rx_transport_cnp_handled_packets_0
  - id: 0x1080000500000001
    name: port_rx_transport_cnp_handled_packets_1
  - id: 0x1080000400000000
    name: port_rx_transport_ecn_packets_0
  - id: 0x1080000400000001
    name: port_rx_transport_ecn_packets_1
  - id: 0x1160000b00000000
    name: pcie_link_latency_total_read_ns
  - id: 0x1160000c00000000
    name: pcie_link_latency_total_read_packets
  - id: 0x1160000d00000000
    name: pcie_link_latency_max_read_ns
  - id: 0x1160000e00000000
    name: pcie_link_latency_min_read_ns
  - id: 0x1180000100000000
    name: global_icmc_request
  - id: 0x1180000200000000
    name: global_icmc_hit
  - id: 0x1180000300000000
    name: global_icmc_miss
```

The ‘Diagnostic Data’ section of the NVIDIA Adapters PRM defines both the diagnostic counter set and the rules for their data IDs

#### IPFIX Receiver

> **This feature is experimental.** It is provided for evaluation only and is not recommended for production. Parameter names, defaults, and output layout may change in future releases without backward compatibility or a migration path.

This provider receives High Frequency Telemetry (HFT) counter records exported over UDP by NVIDIA Spectrum switches running Cumulus Linux, and writes them to disk in binary format with a counter schema and per-field metadata. Read the output with `/opt/mellanox/collectx/bin/clx_read`, packaged in `collectx-clxapidev`.

The provider configures the exporting switches through NVUE, and is enabled simply by supplying switch parameters:

- **Receiver only** — omit all `switch-*` parameters. DTS listens and writes whatever arrives, and never contacts a switch. Use this when the exporters are configured by another system. There is no automatic stop in this mode.
- **Receiver plus switch configuration** — supply `switch-1-ip`, credentials, and `collector-ip`. On start DTS enables HFT export on each switch; on stop it disables it again.

> Switch configuration rewrites `system.telemetry.hft` on every configured switch and clears configuration left from a previous run. Do not run it concurrently with another service that owns switch HFT configuration.

##### Prerequisites

- The DTS host must be able to receive UDP on the receiver port (`4739` by default) from every exporting switch, and DTS data directory must exist and be writable.
- Every switch must have a working network route to `collector-ip` in the VRF it exports from.
- For switch configuration: reachability to each switch's NVUE API (HTTPS port `8765`) and credentials permitted to change telemetry configuration.

##### Ad Hoc Collection

The ad hoc HTTP API starts and stops a collection at runtime without restarting DTS, and is the only way to have DTS configure the switches. Enable the API first:

```
enable-http-api=true
http-port=9117                            # optional
ad-hoc-runner-max-size-bytes=21474836480  # optional as IPFIX data layout maybe larger than default 1GiB
prometheus-cert=/certs/cert.pem           # Ad-hoc signed certificate if not provided it will create self-signed. Path within the container
prometheus-key=/certs/key.pem             # Ad-hoc signed certificate if not provided it will create self-signed. Path within the container
```

###### Start

The request body is JSON. **All values must be strings**, including numbers and booleans. Set `"provider": "ipfix_bin_data"` — if omitted, a diagnostic data high frequency collection starts instead. Provider parameters carry a `provider.` prefix.

```
curl --fail-with-body -sS \
  -H 'Content-Type: application/json' \
  -d '{
        "provider": "ipfix_bin_data",
        "provider.collector-ip": "192.0.2.1",
        "provider.switch-username": "cumulus",
        "provider.switch-password": "REPLACE_ME",
        "provider.switch-insecure": "true",
        "provider.switch-sample-interval-usec": "1000",
        "provider.switch-vrf": "default", # it may be "mgmt" as well
        "provider.switch-1-ip": "192.0.2.11",
        "provider.switch-1-interfaces": "swp1s0,swp1s1",
        "provider.switch-counters": "tx-byte,rx-byte",
        "provider.switch-hft-duration": "60"
      }' \
  http://127.0.0.1:9117/ad-hoc-collection/start
```

JSON

```
{"status":"success","message":"Collection created successfully","collection_id":2}
```

Save the returned `collection_id`.

A success response means only that the configuration was created. It does not confirm that switch configuration worked; poll the status endpoint and watch the DTS log.

###### Status

```
curl --fail-with-body -sS \
  "http://127.0.0.1:9117/ad-hoc-collection/status?collection_id=2"
```

JSON

```
{"status":"success","collection_id_to_state":{"2":"started"}}
```

States are `initialized` (configuration accepted, provider still starting), `started` (collection active), `ended` (switch teardown and receiver shutdown complete), and `unknown`. Omit `collection_id` to get every collection.

###### Stop

```
curl --fail-with-body -sS -X POST \
  "http://127.0.0.1:9117/ad-hoc-collection/stop?provider=ipfix_bin_data"
```

> **Stop selects by provider, not by collection ID.** Omitting `provider` stops *every* active ad hoc collection, and a `collection_id` parameter is ignored here — so `/stop?collection_id=2` also stops everything. `collection_id` applies to the status, GET, and DELETE.

The response means the stop was requested, not finished. Poll the status endpoint until the collection reaches `ended` before stopping or removing the DTS container: DTS must disable HFT on every switch first.

When every configured switch has a nonzero `switch-hft-duration`, the collection also stops on its own about five seconds after the longest duration. If any switch has duration `0`, or no switches are configured, it runs until stopped explicitly.

###### Additional endpoints

| **Method** | **URL** | **Description** | **Query Parameters** |
|---|---|---|---|
| GET | `/ad-hoc-collection/list` | List collection folders | - |
| GET | `/ad-hoc-collection` | Get compressed folder with collection data | `collection_id`, `delta` |
| DELETE | `/ad-hoc-collection` | Remove collection data permanently | `collection_id` |

These three cover the generic collection directory. They reach IPFIX output only when `provider.ipfix-data-path` was left empty (see troubleshooting).

##### Configuration Parameters

In the ad hoc **start** API, prefix every key below with `provider.`.

###### IPFIX Configuration

| **Key** | **Default Value** | **Description** |  |
|---|---|---|---|
| `collector-ip` | - | IPFIX destination address programmed into each switch. Required for switch configuration. |  |
| `switch-username` | None — required | NVUE credentials. There is no default: a switch with an empty username or password is rejected and the provider refuses to load. |  |
| `switch-password` | None — required | NVUE credentials. There is no default: a switch with an empty username or password is rejected and the provider refuses to load. |  |
| `switch-insecure` | false | Skip NVUE TLS certificate verification. Switches with self-signed certificates need either this set to `true` or a CA bundle in `switch-ca-cert`; the CA bundle is preferred, since disabling verification exposes the credentials on the management path. |  |
| `switch-<N>-ip` | - | Management address of switch *N*, numbered from 1. Indices must be contiguous: discovery stops at the first missing one. |  |
| `switch-<N>-interfaces` | - | Comma-separated interfaces for switch *N*, for example `swp1s0,swp1s1`. Must be given per switch — it is not inherited from a shared value, and a switch without it produces no data. |  |
| `switch-counters` | `tx-byte,rx-byte` | Comma-separated NVUE HFT counter names. Names are not validated by DTS; the switch rejects what it does not support. |  |
| `switch-sample-interval-usec` |  | 100 | Switch HFT sample interval in microseconds |
| `switch-hft-duration` | 0 | Switch HFT duration in seconds. `0` means run until stopped explicitly. |  |
| `switch-vrf` | - | VRF the switch uses to send IPFIX. See the note below. |  |
| `ipfix-receiver-bind-device` | - | Bind the receive sockets to a Linux device. Required when IPFIX arrives on the DTS host through a VRF: set it to the VRF master, for example `vrf_r0`. Without it a default-VRF socket does not see the traffic. |  |

For queue-scoped counters, add the matching selector lists: `switch-traffic-classes`, `switch-priority-groups`, and `switch-priorities`, each a comma-separated list of IDs. Any shared `switch-*` key above can be overridden for one switch as `switch-<N>-<key>` — for example `switch-2-counters`.

> **Warning:** **The VRF must be able to reach the collector.** `switch-vrf` only selects which routing table the switch consults; it does not create reachability. If that VRF has no route to `collector-ip`, the switch exports into a black hole: DTS configures HFT successfully, the collection reports `started`, and no data ever arrives. Confirm from the switch first, for example with `ping -I <vrf> <collector-ip>`. Because `collector-ip` can be overridden per switch, switches on different networks can each be given a routable address.

##### Troubleshooting

- The state never becomes `started`**.** Check the DTS log for NVUE authentication, TLS, or apply errors. Confirm credentials are set, TLS is handled with `switch-insecure` or `switch-ca-cert`, switch indices are contiguous, interface and counter names exist on the switch, and the NVUE port is reachable from the container.
- State is `started` but no files appear. This is almost always the data path or the network path. Confirm `ipfix-data-path` is set and writable — standalone writes nothing without it. Confirm the switch can route UDP to `collector-ip` in its VRF, and that `ipfix-receiver-bind-device` names the VRF master if IPFIX arrives through a VRF on the DTS host; in that case packets reach the host and are discarded, showing up as a rising `UdpNoPorts` or `Udp6NoPorts` in `netstat -su`. Also check firewall rules, that the interfaces carry traffic, and note that the first file appears only after the switch has announced its templates.
- Only some switches were configured. Look for a gap in the indices; the first missing `switch-<N>-ip` ends discovery and every higher index is ignored.
- Unrelated collections stopped too. Stop selects by `provider`; any other parameter is ignored and the request stops everything.
- A second run behaves unexpectedly. Let the previous collection reach `ended` first and make sure nothing else is modifying `system.telemetry.hft` concurrently.

#### RDMA Notifications

The RDMA Notifications events provider collects notifications from the RDMA firmware and converts them into DTS events for telemetry purposes.

To enable the RDMA notifications provider, add the following line to the DTS configuration file (`/opt/mellanox/doca/services/telemetry/config/dts_config.ini`):

```
enable-provider=rdma_notifications
```

##### Prerequisites

- RDMA device(s) configured to operate in Ethernet protocol
- OFED installed
- ConnectX-7 or BlueField-3 and later
- Firmware version x.44.0820 or newer

##### Options

| **Name** | **Description** | **Type** | **Default** | **Notes** |
|---|---|---|---|---|
| `rdma-notifications-hca` | HCA used for receive QP, comma separated for multiple HCAs | String | `mlx5_0` |  |
| `rdma-notifications-num-event-indexes` | Number of event indexes | Integer | `1` | This option is relevant for Prometheus Export, in case user wants to store last N events of each type. For proper indexing of Prometheus export, in case the autodetection of fset indexes is disabled, add the configuration option `prometheus-fset-indexes=device_name,idx,syndrome`. |
| `rdma-notifications-num-buffers` | Number of buffers used by QP | Integer | `1000` |  |
| `rdma-notifications-buffer-size` | Size of every buffer used by QP | Integer | `256` |  |
| `rdma-notifications-syndrome-counter-event-interval-sec` | Interval in seconds to export syndrome counter events | Integer | `30` | See "counter event" in event types section. |
| `rdma-notifications-include-syndrome-zero-counters` | Export syndrome counter events if no events are found | Boolean | `false` | There are potentially 2^7 event types. If enabled, an event per syndrome will be sent every `rdma-notifications-syndrome-counter-event-interval-sec`. |
| `rdma-notifications-rt-all-vports` | Set the corresponding field in RDMA telemetry object | Boolean | `true` |  |
| `rdma-notifications-rt-num-vport-ranges` | Number of vport ranges | Integer | `0` | May conflict with `rdma-notifications-rt-all-vports` option. |
| `rdma-notifications-rt-vport-range-[0-3]-max-id` | Vport range maximal ID (inclusive) in RDMA telemetry object | Integer | `0` | This row is for 4 different options. Use one index in every line. Example: `rdma-notifications-rt-vport-range-0-max-id` |
| `rdma-notifications-rt-vport-range-[0-3]-min-id` | Vport range maximal ID (inclusive) in RDMA telemetry object | Integer | `0` | This row is for 4 different options. Use one index in every line. Example: `rdma-notifications-rt-vport-range-0-min-id` |
| `rdma-notifications-qkey` | QKey used for firmware registration | Hexadecimal Integer | `0x100` |  |

##### Events List

There are two types of events provided by the RDMA notifications:

- Notification Event – A direct translation of an RDMA notification into one of four possible event types, based on the notification content
- Counter Event – A periodic aggregation event that reports the total number of events collected for each syndrome

For additional details, refer to the "RDMA Telemetry Notifications" section in the NVIDIA Adapters Programmer's Reference Manual (PRM).

Currently, the CQE with error is the only supported type of RDMA notification.

###### Notification Events

Additional fields are provided for convenience:

- `guid` – A globally unique identifier for the device
- `idx` – The event index, determined by the provider option `rdma-notifications-num-event-indexes`
- `device_name` – The name of the RDMA device, based on the devices listed in `rdma-notifications-hca`

These fields are not specified in the NVIDIA Adapters PRM but are included in the event data to enhance usability.

###### cqe_with_error_responder_ipv4

```
telemetry_counter
msn
syndrome
qp_type
vport_id
source_qpn
destination_qpn
psn
timestamp
dest_ipv4
node_guid
idx
device_name
```

###### cqe_with_error_responder_ipv6

```
telemetry_counter
msn
syndrome
qp_type
vport_id
source_qpn
destination_qpn
psn
timestamp
dest_ipv6
node_guid
idx
device_name
```

###### cqe_with_error_requestor_ipv4

```
telemetry_counter
msn
syndrome
opcode
qp_type
vport_id
source_qpn
destination_qpn
psn
timestamp
dest_ipv4
node_guid
idx
device_name
```

###### cqe_with_error_requestor_ipv6

```
telemetry_counter
msn
syndrome
opcode
qp_type
vport_id
source_qpn
destination_qpn
psn
timestamp
dest_ipv6
node_guid
idx
device_name
```

###### Counter Events

Describing the number of events per syndrome, for each device.

###### cqe_with_error_syndrome_counter

```
syndrome
device_name
node_guid
CQEwE_events
```

#### Adaptive Retx Provider

The `doca_telemetry_adp_retx` provider exposes statistics for the Adaptive Retransmission (ADP-RETX) algorithm configured on supported NVIDIA network devices (BlueField and ConnectX).

The provider collects this telemetry as a histogram, organizing retransmit counts into specific time-range bins. Data can be reported globally for all Queue Pairs (QPs) on a device, or scoped to a specific VHCA ID.

To enable the Adaptive Retx provider, add the following to your configuration:

```
enable-provider=apt_retx
```

##### Options

Histogram parameters are optional. Omitted options are not written to the device; the current device configuration is kept. Set only the fields you want DTS to apply at startup.

| **Name** | **Description** | **Type** | **Notes** |
|---|---|---|---|
| `apt-retx-sample-period-nsec` | Interval between histogram reads, in nanoseconds | Integer | When omitted, the sampling period follows the general DTS `update` interval. With the default `update=1000` ms, the effective sampling period is `1000000000` ns (1 second). An explicitly configured value overrides the `update` interval. |
| `apt-retx-num-bins` | Number of histogram bins | Integer | Applied only when set. Must be > 0; clamped to device maximum. |
| `apt-retx-bin0-width` | Width of bin 0 | Integer | Applied only when set. Units depend on `apt-retx-time-unit`. Max 65535. |
| `apt-retx-bin1-width` | Width of bin 1 | Integer | Applied only when set. Basis for bins 2..N. Units depend on `apt-retx-time-unit`. |
| `apt-retx-bin-width-mode` | Bin width growth mode | Integer | `0` = fixed (bin 0 = `bin0-width`; bins 1..N step by `bin1-width`). `1` = double (each bin 2× previous). |
| `apt-retx-time-unit` | Time unit for bin widths | Integer | `1` = ns, `2` = µs, `4` = 100 µs, `8` = ms. Falls back if device does not support the requested unit. |
| `apt-retx-vhca-id` | Scope histogram to one VHCA | Integer | `0` = whole PF (all QPs). Non-zero = that VHCA only. Omitted = keep device value. |

#### PHY Provider

The PHY provider collects telemetry exposed by the installed DOCA Telemetry PHY API. Starting with DTS 1.27, the provider supports the full API surface rather than only transceiver module temperature. Depending on device, firmware, and library capabilities, collected data may include operation and supported-state information, troubleshooting information, module telemetry, error counters and BER information, FEC histograms, management cable DDM, system temperature and power, SNR samples, laser-monitor samples, PAM4 level-transition samples, pre-FEC BER samples, FERC samples, and SEW maximum samples.

Only capabilities reported as supported by the device are collected. Therefore, the set of emitted fields can differ between devices and software versions.

Enable it in the DTS config:

```
enable-provider=phy
```

By default, all supported PHY fields are collected. To restrict collection, specify a field-set file. For example to collect only module temperature:

```
phy-fieldset-file=/config/prometheus_configs/cset/phy_module_temperature.fset
```

For prerequisites and complete field definitions - see Phy API documentation in DOCA Telemetry library.

#### PCI Provider

The PCI provider collects PCIe status and performance information. Enable it in the DTS configuration:

```
enable-provider=pci
```

This provider uses the [DOCA Telemetry PCI](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-pci) API and has the same prerequisites.

By default, the provider gathers telemetry for all HCAs. To specify the devices to sample, set `pci-devices` to a comma-separated list of RDMA device names. For example:

```
pci-devices=mlx5_0,mlx5_1
```

Some information provided by this provider may contain strings, which can negatively affect time-series exports. To add a time series with the counter name `timestamp` and all collected strings as labels, set:

```
pci-enable-management-info-strings=true
```

List of counters:

| Name | Description |
|---|---|
| `link_width_enabled` | Maximum link width enabled (PCI lanes; -1 if unknown) |
| `link_speed_enabled_g` | Maximum link speed enabled (-1 if unknown) |
| `link_width_active` | Active link width (PCI lanes; -1 if unknown) |
| `link_speed_active_g` | Active link speed (-1 if unknown) |
| `max_read_request_size` | Max read request size in bytes (-1 if unknown) |
| `max_payload_size` | Max payload size in bytes (-1 if unknown) |
| `link_peer_max_speed_g` | Peer max link speed (-1 if unknown) |
| `num_of_pfs` | Number of Physical Functions (PFs) |
| `num_of_vfs` | Number of Virtual Functions (for all PFs) |
| `bdf0` | Bus Device Function — only for function0 |
| `pci_power` | Power reported by the PCI device (Watts; 0 = unknown) |
| `lane0_physical_position` | Physical lane position of logical lane0 |
| `precode_sup` | 1 if precoding is supported for current speed |
| `precode_active` | 1 if precoding is active for current speed |
| `flit_sup` | 1 if flit is supported for current speed |
| `flit_active` | 1 if flit is active for current speed |
| `correctable_error_detected` | 1 if a correctable error was detected |
| `non_fatal_error_detected` | 1 if a non-fatal error was detected |
| `fatal_error_detected` | 1 if a fatal error was detected |
| `unsupported_request_detected` | 1 if an unsupported request was detected |
| `aux_power_detected` | 1 if aux power was detected |
| `transaction_pending` | 1 if a transaction is pending |
| `tx_overflow_buffer_pkt` | Packets dropped due to lack of PCIe buffers or receive path from NIC toward host |
| `tx_overflow_buffer_marked_pkt` | Packets marked due to lack of PCIe buffers or receive path from NIC toward host |
| `rx_errors` | Transitions to recovery due to framing and CRC (DLLP/TLP) errors |
| `tx_errors` | Transitions to recovery due to EIEOS and TS errors |
| `crc_error_dllp` | Transitions to recovery due to CRC DLLP errors |
| `crc_error_tlp` | Transitions to recovery due to CRC TLP errors |
| `outbound_stalled_reads` | % of last second NIC had outbound non-posted reads but lacked credits |
| `outbound_stalled_writes` | % of last second NIC had outbound posted writes but lacked credits |
| `outbound_stalled_reads_events` | Events where `outbound_stalled_reads` was above threshold |
| `outbound_stalled_writes_events` | Events where `outbound_stalled_writes` was above threshold |
| `fec_correctable_error_counter` | FEC correctable error counter |
| `fec_uncorrectable_error_counter` | FEC uncorrectable error counter |
| `l0_to_recovery` | Total L0→recovery (sum of EIEOS, TS, framing, retrain causes) |
| `effective_ber_magnitude` | Effective BER = `effective_ber_coef` × 10^(-`effective_ber_magnitude`) |
| `effective_ber_coef` | Effective BER coefficient |
| `fber_magnitude` | FBER = `fber_coef` × 10^(-`fber_magnitude`) |
| `fber_coef` | FBER coefficient |
| `pci_latency_bucket{le="..."}` | Cumulative count of reads with latency ≤ threshold (nanoseconds) |
| `pci_latency_bucket{le="+Inf"}` | Total read count |
| `pci_latency_sum` | Estimated total latency (nanoseconds); see caveat below |
| `pci_latency_count` | Total number of PCI reads counted |

If `pci-enable-management-info-strings=true`, the Prometheus output below demonstrates the expected time series which contains all the strings as labels:

```
timestamp{data_type="pci_management_info_strings_event",  source="lego02", link_bdf="0000:01:00.0", device_name="mlx5_0", pwr_status="N/A", port_type="upstream", lane_reversal="straight"}  1782109632836 1782109632836
```

### Aggregation Providers

Unlike direct telemetry collectors, aggregation providers function as intermediaries. They receive, pool, and consolidate telemetry data from external applications or remote endpoints before routing it to the system's configured data exporters.

#### Fluent Aggregator

`fluent_aggr` listens on a port for [Fluent Bit Forward protocol](https://docs.fluentbit.io/manual/pipeline/outputs/forward) input connections. Received data can be streamed via a [Fluent Bit](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Fluent-Bit) exporter.

The default port is 42442. This can be changed by updating the following option:

```
fluent-aggr-port=42442
```

#### Prometheus Aggregator

`prometheus_aggr` polls data from a list of Prometheus endpoints.

Each endpoint is listed in the following format:

```
prometheus_aggr_endpoint.{N}={host_name},{host_port_url},{poll_inteval_msec}
```

Where N starts from 0.

Aggregated data can be exported via a Prometheus Aggr Exporter endpoint.

## Data Exporters

DTS can send the collected data to the following outputs:

- [Data writer](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Data-Writer) (saves binary data to disk)
- [Prometheus](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Prometheus) endpoint (keeps the most recent data to be pulled)
- [Fluent Bit](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Fluent-Bit) (push-model streaming)
- [Open Telemetry exporter](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Open-Telemetry-Exporter) (push-model streaming)
- [Prometheus Remote write exporter](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Prometheus-Remote-Write-Exporter) (push-model streaming)

### Data Writer

The data writer is disabled by default to save space on BlueField. Steps for activating data write during debug can be found under section [Enabling Data Output](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Enabling-Data-Output).

The schema folder contains JSON-formatted metadata files which allow reading the binary files containing the actual data. The binary files are written according to the naming convention shown in the following example (`apt install tree`):

```
tree /opt/mellanox/doca/services/telemetry/data/
/opt/mellanox/doca/services/telemetry/data/
├── {year}
│   └── {mmdd}
│        └── {hash}
│             ├── {source_id}
│             │   └── {source_tag}{timestamp}.bin
│             └── {another_source_id}
│                  └── {another_source_tag}{timestamp}.bin
└── schema
    └── schema_{MD5_digest}.json
```

New binary files appears when the service starts or when binary file age/size restriction is reached. If no schema or no data folders are present, refer to the [Troubleshooting](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Troubleshooting) section.

`source_id` is usually set to the machine hostname. `source_tag` is a line describing the collected counters, and it is often set as the provider's name or name of user-counters.

Reading the binary data can be done from within the DTS container using the following command:

```
crictl exec -it <Container ID> /opt/mellanox/collectx/bin/clx_read -s /data/schema /data/path/to/datafile.bin
```

The path to the data file must be an absolute path.

Example output:

```
{
    "timestamp": 1634815738799728,
    "event_number": 0,
    "iter_num": 0,
    "string_number": 0,
    "example_string": "example_str_1"
}
{
    "timestamp": 1634815738799768,
    "event_number": 1,
    "iter_num": 0,
    "string_number": 1,
    "example_string": "example_str_2"
}
```

### Prometheus

The standard Prometheus endpoint retains the most recent data for pull-based collection by a Prometheus server. This endpoint is enabled by default on port `9100`.

#### Data Retrieval & Formatting

To verify that data is available, run the following command on the BlueField device:

```
curl -s http://0.0.0.0:9100/metrics
```

This returns counters in the standard format: `counter_name {list of meta fields} counter_value timestamp`.

You can also request alternative output formats:

- JSON: `curl -s http://0.0.0.0:9100/json/metrics`
- CSV: `curl -s http://0.0.0.0:9100/csv/metrics`

#### Retrieving Schema Metadata

You can retrieve the schema metadata used by DTS by querying the management endpoint:

```
curl -s http://0.0.0.0:9100/management/schema
```

To fetch a specific schema, append the `schema_id` URI parameter using one of the IDs listed in the previous response:

```
curl -s http://0.0.0.0:9100/management/schema?schema_id=xxx
```

To view all available schemas, run:

```
curl -s http://0.0.0.0:9100/management/schema?schema_id=all
```

#### Configuration Details (`dts_config.ini`)

You can customize the endpoint (including changing the default `9100` port) using the following parameters in `dts_config.ini`:

- Disable Prometheus – Comment out the `prometheus=http://0.0.0.0:9100` line.

- Enable HTTPS – Change the prefix to `https` and ensure the server key and certificate files are located in the DTS config volume:

    ```
    prometheus=https://0.0.0.0:9100
    prometheus-cert=/config/certs/server.crt
    prometheus-key=/config/certs/server.key
    ```

- Filter by name/tag – Provide a comma-separated list of counter names or data source tags to ignore. Because the Prometheus exporter cannot be used for streaming, users should add tags to ignore all streaming data. By default, `FI_metrics` are disabled:

    ```
    prometheus-ignore-names=counter_name1,counter_name2
    prometheus-ignore-tags=FI_metrics
    ```

- Custom data indexing – By default, DTS manages the Prometheus indexing mechanism automatically. However, users can override this to keep multiple data records with different index values (these index fields are added to Prometheus labels):

    ```
    # Comma-separated counterset description for Prometheus indexing:
    prometheus-indexes=idx1,idx2

    # Comma-separated fieldset description for Prometheus indexing:
    # Note: Starting in version 1.22, fset indexes are autodetected based on the provider's built-in schema. Set this to override:
    prometheus-fset-indexes=idx1,idx2
    ```

#### Prometheus Aggregator Exporter

Unlike the standard pull endpoint, the Prometheus Aggregator Exporter keeps the latest data aggregated from *multiple* polled endpoints using `prometheus_aggr`.

To enable this provider, set the host and port in `dts_config.ini`:

```
prometheus-aggr-exporter-host=0.0.0.0
prometheus-aggr-exporter-port=33333
```

##### Full Configuration Example

This example enables aggregation from two endpoints (sampled every 1000ms and 3000ms, respectively) and exports the aggregated data on port `33333`.

```
enable-provider=prometheus_aggr
prometheus_aggr_endpoint.0=AAA,http://0.0.0.0:9000,1000
prometheus_aggr_endpoint.1=BBB,http://0.0.0.0:9002/metrics,3000
prometheus-aggr-exporter-host=0.0.0.0
prometheus-aggr-exporter-port=33333
```

The endpoint name is automatically added as a label to the metrics (e.g., `ep_name=AAA` for the first endpoint).

### Fluent Bit

Fluent Bit allows streaming to multiple destinations. Destinations are configured in `.exp` files that are documented in-place and can be found under:

```
/opt/mellanox/doca/services/telemetry/config/fluent_bit_configs
```

Fluent Bit allows exporting data via "Forward" protocol which connects to the Fluent Bit/FluentD instance on customer side.

Export can be enabled manually:

1. Uncomment the line with `fluent_bit_configs=…` in `dts_config.ini`.
2. Set `enable=1` in required `.exp` files for the desired plugins.
3. Additional configurations can be set according to instructions in the `.exp` file if needed.
4. Restart the DTS.
5. Set up receiving instance of Fluent Bit/FluentD if needed.
6. See the data on the receiving side.

Export file destinations are set by configuring `.exp` files or creating new ones. It is recommended to start by going over documented example files. Documented examples exist for the following supported plugins:

- forward
- file
- stdout
- kafka
- es (elastic search)
- influx

All `.exp` files are disabled by default if not configured by `initContainer` entry point through `.yaml` file.

To forward the data to several destinations, create several `forward_{num}.exp` files. Each of these files must have their own destination host and port.

#### Export File Configuration Details

Each export destination has the following fields:

- `name` – configuration name
- `plugin_name` – Fluent Bit plugin name
- `enable` – 1 or 0 values to enable/disable this destination
- `host` – the host for Fluent Bit plugin
- `port` – port for Fluent Bit plugin
- `msgpack_data_layout` – the msgpacked data format. Default is `flb_std`. The other option is custom. See section [Msgpack Data Layout](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Msgpack-Data-Layout) for details.
- `plugin_key=val` – key-value pairs of Fluent Bit plugin parameter (optional)
- `counterset`/`fieldset` – file paths (optional). See details in section [Cset/Fset Filtering](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Cset/Fset-Filtering).
- `source_tag=source_tag1,source_tag2` – comma-separated list of data page source tags for filtering. The rest tags are filtered out during export. Event tags are event provider names. All counters can be enabled/disabled only simultaneously with a `counters` keyword.

Use `#` to comment a configuration line.

#### Msgpack Data Layout

Data layout can be configured using `.exp` files by setting `msgpack_data_layout=layout`. There are two available layouts: Standard and Custom.

The standard `flb_std` data layout is an array of 2 fields:

- timestamp double value
- a plain dictionary (key-value pairs)

The standard layout is appropriate for all Fluent Bit plugins. For example:

```
[timestamp_val, {"timestamp"->ts_val, type=>"counters/events", "source"=>"source_val", "key_1"=>val_1, "key_2"=>val_2,...}]
```

The custom data layout is a dictionary of meta-fields and counter fields. Values are placed into a separate plain dictionary. Custom data format can be dumped with `stdout_raw` output plugin of Fluent-Bit installed or can be forwarded with `forward` output plugin.

Counters example:

```
{"timestamp"=>timestamp_val, "type"=>"counters", "source"=>"source_val", "values"=> {"key_1"=>val_1, "key_2"=>val_2,...}}
```

Events example:

```
{"timestamp"=>timestamp_val, "type"=>"events", "type_name"=>"type_name_val", "source"=>" source_val", "values"=>{"key_1"=>val_1, "key_2"=>val_2,...}}
```

#### Cset/Fset Filtering

Each export file can optionally use one `cset` and one `fset` file to filter DTS counters and events data.

- `cset` contains tokens per line to filter data with `"type"="counters"`.
- `fset` contains several blocks started with the header line `[event_type_name]` and tokens under that header. An Fset file is used to filter data with `"type"="events"`.

If several tokens must be matched simultaneously, use `<tok1>+<tok2>+<tok3>`. Exclusive tokens are available as well. For example, the line `<tok1>+<tok2>-<tok3>-<tok4>` filters names that match both tok1 and tok2 and do not match tok3 or tok4.

The following are the details of writing `cset` files:

```
# Put tokens on separate lines
# Tokens are the actual name 'fragments' to be matched
# port$ # match names ending with token "port"
# ^port # match names starting with token "port"
# ^port$ # include name that is exact token "port
# port+xmit # match names that contain both tokens "port" and "xmit"
# port-support # match names that contain the token "port" and do not match the "-" token "support"
#
# Tip: To disable counter export put a single token line that fits nothing
```

The following are the details of writing `fset` files:

```
# Put your events here
# Usage:
#
# [type_name_1]
# tokens
# [type_name_2]
# tokens
# [type_name_3]
# tokens
# ...
# Tokens are the actual name 'fragments' to be matched
# port$ # match names ending with token "port"
# ^port # match names starting with token "port"
# ^port$ # include name that is exact token "port
# port+xmit # match names that contain both tokens "port" and "xmit"
# port-support # match names that contain the token "port" and do not match the "-" token "support"

# The next example will export all the "tc" events and all events with type prefix "ethtool_" "ethtool" are filtered with token "port":
# [tc]
#
# [ethtool_*]
# packet

# To know which event type names are available check export and find field "type_name"=>"ethtool_event_p0"
# ...
# Corner cases:
# 1. Empty fset file will export all events.
# 2. Tokens written above/without [event_type] will be ignored.
# 3. If cannot open fset file, warning will be printed, all event types will be exported.
```

### NetFlow Exporter

NetFlow exporter must be used when data is collected as NetFlow packets from the telemetry client applications. In this case, DOCA Telemetry Exporter NetFlow API sends NetFlow data packages to DTS via IPC. DTS uses NetFlow exporter to send data to the NetFlow collector (3rd party service).

To enable NetFlow exporter, set `netflow-collector-ip` and `netflow-collector-port` in `dts_config.ini`. `netflow-collector-ip` could be set either to IP or an address.

For additional information, refer to the `dts_config.ini` file.

### Open Telemetry Exporter

DTS is capable of streaming telemetry data to an Open Telemetry receiver using the HTTP-based OTLP metrics protocol. The exporter is disabled by default and is configured via `dts_config.ini`.

Reference documentation:

- [Open Telemetry Metrics Service API](https://github.com/open-telemetry/opentelemetry-proto/blob/v1.2.0/opentelemetry/proto/collector/metrics/v1/metrics_service.proto)
- [OTLP Specification 1.3.0](https://opentelemetry.io/docs/specs/otlp/)

#### Transport & Security Configurations

The exporter supports OTLP over HTTP (`/v1/metrics`) with the payload encoded as JSON by default, as well as OTLP over gRPC. Mutual TLS (using a client certificate, key, and CA bundle) is supported for both transports.

To enable telemetry streaming, set the destination of the Open Telemetry receiver using one of the following configurations:

##### Insecure OTLP over HTTP

```
open-telemetry-receiver=http://0.0.0.0:9502/v1/metrics
```

This example expects the running Open Telemetry receiver to be bound to port 9502 on the host running the DTS instance. Section "[Open Telemetry Metrics Receiver Sample Configuration](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Open-Telemetry-Metrics-Receiver-Sample-Configuration)" provides an example of the Open Telemetry receiver configuration.

##### OTLP over HTTP with TLS

```
open-telemetry-receiver=https://0.0.0.0:9504/v1/metrics
open-telemetry-cert-file=certs/client.pem
open-telemetry-key-file=certs/client.key
open-telemetry-ca-file=certs/ca.pem
```

##### Insecure OTLP over gRPC

```
open-telemetry-transport=grpc
open-telemetry-receiver=0.0.0.0:9501
```

##### OTLP over gRPC with TLS

```
open-telemetry-transport=grpc
open-telemetry-receiver=0.0.0.0:9503
open-telemetry-cert-file=certs/client.pem
open-telemetry-key-file=certs/client.key
open-telemetry-ca-file=certs/ca.pem
```

#### Advanced Data & Filtering Configurations

You can heavily customize the data stream using the following optional parameters in `dts_config.ini`:

##### Counterset and Fieldset

Apply specific filters to the data stream:

```
open-telemetry-counter-set=slow_counters
open-telemetry-field-set=slow_counters
```

Refer to section "[Counterset and Fieldset](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Counterset-and-Fieldset-Files)" for more information.

##### Per-data-point Attributes

By default, attributes are assigned efficiently at the highest hierarchy. If your pipeline (e.g., Prometheus DB) requires attributes assigned directly per data point, enable this setting:

```
open-telemetry-with-data-point-attributes=true
```

##### Bulk Export Sizing

Data is sent in bursts of up to 100 data points by default. You can alter this bulk size:

```
open-telemetry-bulk-size=20
```

##### Start Timestamp

Include the DTS start timestamp in the export:

```
open-telemetry-set-start-timestamp=true
```

##### Description Field

Include the description field in the exported data:

```
open-telemetry-with-description=true
```

#### Serialization Overrides

The default serialization logic uses a customized JSON encoder. You can override this behavior:

- Use official protobuf serializer: Encode the payload as Protobuf instead of JSON:

    ```
    open-telemetry-fast-serializer=false
    open-telemetry-binary-protobuf=true
    ```

- Cumulative sum metrics: Change the default aggregation temporality to `Cumulative` for all Sum metrics (effectively marking them as unspecified):

    ```
    open-telemetry-sum-is-always-cumulative=off
    ```

#### Open Telemetry Metrics Receiver Sample Configuration

The following is a sample Open Telemetry server configuration file (`collector-config.yaml`) that aligns with the port assignments used in the examples above:

```
receivers:
  otlp/insecure:
    protocols:
      grpc:
        endpoint: 0.0.0.0:9501
      http:
        endpoint: 0.0.0.0:9502

  # Secure endpoints with TLS
  otlp/secure:
    protocols:
      grpc:
        endpoint: 0.0.0.0:9503
        tls:
          cert_file: /etc/otel/tls/server.crt
          key_file: /etc/otel/tls/server.key
      http:
        endpoint: 0.0.0.0:9504
        tls:
          cert_file: /etc/otel/tls/server.crt
          key_file: /etc/otel/tls/server.key

exporters:
  debug:
    verbosity: detailed

service:
  pipelines:
    traces:
      receivers: [otlp/insecure, otlp/secure]
      exporters: [debug]
    metrics:
      receivers: [otlp/insecure, otlp/secure]
      exporters: [debug]
    logs:
      receivers: [otlp/insecure, otlp/secure]
      exporters: [debug]
```

#### Running the Open Telemetry Instance

Use the following Docker command to launch the Open Telemetry collector using the configuration file and certificates mounted from your current directory:

Bash

```
docker run --rm --name "$(whoami)_open_telemetry" -p 9501:9501 -p 9502:9502 -p 9503:9503 -p 9504:9504 \
    -v $(pwd)/data:/data -v $(pwd)/collector-config.yaml:/etc/otelcol/config.yaml -v $(pwd)/certs:/etc/otel/tls otel/opentelemetry-collector
```

### Prometheus Remote Write Exporter

DTS can stream the telemetry data towards an external Prometheus service with an enabled metrics receiver. If enabled, the DTS data exporter acts as a Prometheus remote write protocol "Sender", streaming telemetry data towards a Prometheus server using remote write protocol.

Refer to [Prometheus Remote Write Specification](https://prometheus.io/docs/concepts/remote_write_spec/) for more information.

To enable telemetry data streaming:

```
remote-write-receiver=http://0.0.0.0:9090/api/v1/write
```

This example assumes the running Prometheus remote write receiver to be bound to port 9090 on the host running the DTS instance.

For example, a Prometheus remote write receiver could be run using the following command:

Bash

```
docker run -p 9090:9090 prom/prometheus --config.file=/etc/prometheus/prometheus.yml \
    --storage.tsdb.path=/prometheus --web.console.libraries=/usr/share/prometheus/console_libraries \
    --web.console.templates=/usr/share/prometheus/consoles --web.enable-remote-write-receiver
```

The Prometheus remote write exporter can be configured to apply counter-set or field-set to the data stream, similar to the [Open Telemetry exporter](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-Open-Telemetry-Exporter):

```
remote-write-counter-set=slow_counters
remote-write-field-set=slow_counters
```

The Prometheus remote write exporter sends data in bulk, combining bursts when possible. By default, the size of the bulk is up to 100 data points. If necessary, the size of the bulk can be altered using the bulk-size configuration parameter. For example:

```
remote-write-bulk-size=20
```

By default the posted telemetry follows V1 (see [remote write spec](https://prometheus.io/docs/specs/prw/remote_write_spec/)). To enable V2 export, set:

```
remote-write-v2=true
```

### Load Balancer Exporter

The load balancer exporter is an exporter which distributes or copies data between multiple instances of another (secondary) exporter.

For example, the number of instances may be set as follows depending on the use case:

| **Variable** | **Description** | **Default** | **Example** | **Required** | **Notes** |
|---|---|---|---|---|---|
| `loadbalancer-exporter-name` | Name of the secondary exporter to load: `open_telemetry`, `remote_write` | N/A | `open_telemetry` | Yes |  |
| `loadbalancer-num-instances` | Number of instances to create of the secondary exporter | N/A | `2` | Yes | Inferred when using `loadbalancer-INDEX-KEY` parameters |
| `loadbalancer-mode` | Balancing mode. Possible values: `distribution`; `replication`. | `distribution` | `replication` | No |  |
| `loadbalancer-INDEX-KEY` | General prefix for key-value parameters to specific export instance | N/A | `loadbalancer-0-open-telemetry-receiver=http://0.0.0.0:9502/v1/metrics` | No | Index is 0-based. KEY expected be an option supported of the used exporter. See exporter description for list of options. |
| `loadbalancer-exporter-config-var` | Variable name to substitute for instances of the secondary exporter | N/A | `open-telemetry-receiver` | No | Will be deprecated. Use `loabalancer-INDEX-KEY` instead. |

If any of the required variables is missing, the load balancer will not start.

When `loadbalancer-INDEX-KEY` and `loadbalancer-exporter-config-var` are not used, all instances are created equal, and their configuration is done according to other available configuration. If none of the instance configuration variables exist, that instance is created with other available configuration.

For example, the following is a section of the `dts_config.ini` configuration file which provides a sample of enabling load balancer to run 2 OTLP exporter instances:

```
loadbalancer-exporter-name=open_telemetry
loadbalancer-mode=replication
loadbalancer-0-open-telemetry-receiver=http://10.141.160.210:9502/v1/metrics
loadbalancer-1-open-telemetry-receiver=http://10.141.160.211:9502/v1/metrics
```

The default behavior is to export the entire collected data. To restrict the export interval of different instances (multirate export), add the required interval in seconds:

```
loadbalancer-0-open-telemetry-export-interval=30
loadbalancer-1-open-telemetry-export-interval=60
```

### Distributed Real Time Analysis Exporter

The Real Time Analysis (RTA) Exporter is a powerful tool designed to export real-time analytics data from DTS. It provides seamless integration with various data sources and destinations, allowing you to efficiently collect, process, and export analytics information in real-time. One of its key features is the ability to run an HTTP server at a preconfigured port, allowing for remote management of [Lua](https://www.lua.org/) scripts used in data processing.

It allows to get relevant insights based on telemetry data without the overhead of aggregation and central analysis. Potential use cases can be running link health tests (by analyzing L1 data) before executing an AI job (saving cluster time by avoiding starting a job on a bad link), or any other custom logic that is able to run on-demand \\ on-going and uses telemetry data as input.

To enable this exporter, the lua scripts folder path (in DTS container filesystem) should be specified in DTS config file

```
lua-script-dir=/config/rta/lua_scripts
```

The default DTS configuration folder contains several Lua scripts that can be used as an example. The section below describes the API

This provider can run an HTTP server for RESTful interface of Lua scripts management.

Below are the parameters that can be modified to change the default logic:

```
rta-enable-http-api=true
rta-http-port=1812
```

#### Additional Configuration Parameters

| **Option Name** | **Description** | **Example** |
|---|---|---|
| `rta-inqueue` | Size of the inbound data page processing queue. Default is 10. | `5` |
| `rta-outqueue` | Size of the outgoing Prometheus write queue. Default is 1000. | `5000` |
| `rta-threads` | Number of threads to run the remote write exporter. Default is 1. | `2` |
| `rta-counter-set` | Name of the counter set to apply to the data stream. | `low_freq` |
| `rta-field-set` | Name of the field set to apply to the data stream. | `low_freq` |
| `rta-metrics-capacity` | Defines the default maximum size of the buffer that stores the most recent metric values. | `16` |
| `rta-max-metrics-capacity` | Maximum capacity for metrics storage | `10000` |
| `rta-enable-http-api` | Enables RTA HTTP API requests. | `true` |
| `rta-http-port` | RTA HTTP server port. | `1814` |
| `rta-ufm-events-endpoint` | (In case UFM is running) URL of the UFM events endpoint for posting external events. | `https://127.0.0.1/ufmRestV3/app/events/external_events` |
| `rta-ufm-access-token` | (In case UFM is running) Access token used for authentication when posting events to UFM. | `fJiq6mvCjMiQn6ZFwmKJxWygd8O2pX` Corresponds to `r-ufm114` |
| `rta-skip-unchanged-data-points` | Skips unchanged data points during processing if set to `true`. | `true` |
| `rta-script-log-lines-size` | Maximum number of log lines to keep per script | `1000` |
| `rta-lua-disallow-list` | Comma-separated list of forbidden Lua functions | `io.open,io.popen,os.execute,dofile,loadfile,require` |
| `rta-lua-allow-functions-list` | Comma-separated list of allowed Lua functions for scripts | `print,ipairs,pairs,type,tostring,tonumber` |
| `rta-lua-allow-libraries-list` | Comma-separated list of allowed Lua libraries for scripts | `math,string,table` |

#### Lua Script Requirements

- If the script implements the `isEnabled()` function, it must return `true` for the script to be enabled. If this function is not implemented, the script will be disabled by default.
- Scripts must provide a set of metric names to be filtered for processing by implementing the `getMetricNames()` function.
- If a script is disabled, doesn't implement `getMetricNames()`, or returns an empty set of metric names, it will not be loaded.

#### Lua Scripts Workflow

The RTA Exporter plugin processes data in two ways:

1. 1. Periodic:
        - At the end of each data page, the plugin calls the `processDataPageCompleted()` Lua function.
        - This function allows the Lua script to process the collected data.
2. On demand via HTTP server (see the [HTTP REST API](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-telemetry-service-guide#id-(3.6.0%29DOCATelemetryServiceGuide-HTTP-REST-API) section).

#### Lua Script Examples

Lua scripts for RTA Exporter are available in `/opt/mellanox/doca/services/telemetry/config/rta/lua_scripts`. The following are examples for analyzing `sysfs` provider counters:

- `sysfs_normalized_cbw.lua` – Calculates the percentage of theoretical maximum bandwidth lost due to congestion on InfiniBand ports
- `sysfs_check_link_state.lua` – Monitors six key InfiniBand link metrics to verify that links are properly configured and operational

#### Lua Scripts API

There are 2 directions of function calls:

- DTS calls Lua script functions
- Lua script calls DTS functions

##### Lua Script Functions

2 functions are required - `isEnabled` and `getMetricNames`

###### isEnabled()

Determines if the script should be loaded.

```
function isEnabled()
    return true -- or false
end
```

###### getMetricNames()

Provides a set of metric names to be filtered for processing.

```
function getMetricNames()
    return {"metric1", "metric2", "metric3"}
end
```

###### processDataPageCompleted()

Processes collected data at the end of each data page.

```
function processDataPageCompleted()
    -- Implementation for processing data
end
```

###### getMetricsCapacity()

Defines the maximum size of the buffer that stores the most recent metric values.

```
function getMetricsCapacity()
    return 20 -- Example: Set the buffer size to 20 entries
end
```

###### processChangedMetricsOnly()

This function instructs the host application (CLX) to provide only metrics that have changed since the last time the script accessed them.

```
function processChangedMetricsOnly()
    return true -- Receive only updated metrics data
end
```

- Purpose: Optimizes data processing by instructing the host application to provide only metrics with new values since the script last accessed them. This can significantly improve performance and reduce unnecessary data transfer.
- Return value:
    - `true`: The host application will provide only metrics that have changed since the last access by the script.
    - `false`: The host application will provide all metrics, regardless of whether they've changed.

###### processDataMinPeriodMs()

Returns the minimum delay in milliseconds between calls to `processDataPageCompleted()`. This function helps reduce the frequency of calls if data pages are completed too quickly.

```
function processDataMinPeriodMs()
    return 5000 -- Example: Ensure processDataPageCompleted() is called at least 5 seconds apart
end
```

- Purpose: This function allows you to control maximum frequency at which `processDataPageCompleted()` is called when multiple data pages are completed in rapid succession.
- Note: The frequency of data pages becoming ready for processing is controlled by the CLX configuration. If the `processDataMinPeriodMs()` value is lower than the interval at which data pages are completed (as set by CLX), `processDataPageCompleted()` will be called on each data page completion, as the delay condition will always be met.
- If data pages are completed more frequently than the specified delay, `processDataPageCompleted()` will be called less often to prevent excessive processing.

###### processData()

Processes data on demand when requested via the HTTP API.

```
function processData()
    -- Your logic here to process data
    -- For example, let's assume a simple response
    return "Data processed successfully","text/plain; charset=utf-8"
end
```

The `processData()` function is an optional function in Lua scripts that is only required when the script is executed on demand. It processes data and returns a response. When implemented, it must return two values:

1. `Response Content` (string): The actual data or message to be sent back
2. `Content Type` (string): Specifies how the response should be interpreted

Return Values

- `First Value`: The response content as a string
- `Second Value`: The content type as a string (e.g., `"text/plain; charset=utf-8"`)

Content Type Examples

- `"text/plain; charset=utf-8"` - For plain text responses
- `"text/html; charset=utf-8"` - For HTML responses
- `"application/json"` - For JSON responses

‌

- Purpose: This function allows scripts to handle on-demand data processing requests initiated through the RTA HTTP API.
- Note: The `processData()` function is called independently of the regular data page processing cycle and is used for ad-hoc data processing tasks.

##### DTS functions that can be called from Lua script

The RTA Exporter plugin provides several functions implemented by DTS that allow Lua scripts to interact with metrics data. These functions are prefixed with `clx_` and are designed to be called from within the `processDataPageCompleted()` and `processData()`functions in your Lua scripts.

###### clx_get_updated_metric_names(metricNames)

This function returns a list of metric names that have been updated since the last access.

```
function clx_get_updated_metric_names(metricNames)
```

- Parameters:
    - `metricNames`: A table of metric names to check for updates.
- Returns:
    - A table containing the names of metrics that have been updated.

###### clx_create_label_sets_iterator(metric_name, skip_unchanged)

This function creates an iterator for label sets associated with a given metric.

```
for label_set_index, labels in clx_create_label_sets_iterator(metric_name, skip_unchanged) do
    -- Process data
end
```

- Parameters:
    - `metric_name`: The name of the metric to iterate over.
    - `skip_unchanged`: A boolean indicating whether to skip label sets that haven't changed.
- Returns:
    - An iterator that yields pairs of `label_set_index` and `labels` for the specified metric.

###### clx_get_last_data_points(metric_name, label_set_index)

Retrieves both timestamps and corresponding values for a specific metric and label set index.

```
local timestamps, values = clx_get_last_data_points(metric_name, label_set_index)
```

- Parameters:
    - `metric_name`: The name of the metric.
    - `label_set_index`: The index of the label set associated with the metric.
- Returns:
    - `timestamps`: A table of timestamps corresponding to the data points.
    - `values`: A table of values corresponding to the timestamps.

###### clx_get_last_metric_values_by_index(metric_name, label_set_index, n)

Retrieves the last `n` values for a specific metric and label set index.

```
local values = clx_get_last_metric_values_by_index(metric_name, label_set_index, n)
```

- Parameters:
    - `metric_name`: The name of the metric.
    - `label_set_index`: The index of the label set associated with the metric.
    - `n`: The number of last values to retrieve.
- Returns:
    - A table containing the last `n` values for the specified metric and label set index.

###### clx_get_labels_set(label_set_index)

Retrieves the labels set for a given label set index.

```
local labels = clx_get_labels_set(label_set_index)
```

- Parameters:
    - `label_set_index`: The index of the label set to retrieve.
- Returns:
    - A table containing the labels set for the specified index.

###### clx_get_last_metric_values(metric_name, labels, n)

This function retrieves the last `n` values for a specific metric and label set.

```
function clx_get_last_metric_values(metric_name, labels, n)
```

- Parameters:
    - `metric_name`: The name of the metric.
    - `labels`: The label set associated with the metric.
    - `n`: The number of last values to retrieve.
- Returns:
    - A table containing the last `n` values for the specified metric and label set.

###### clx_get_all_metrics_data_points(label_set_index, n)

This function retrieves historical data points for a set of metrics

```
local timestamps, values = clx_get_all_metrics_data_points(label_set_index, n)
```

- Parameters:
    - `label_set_index`: number - Index of the label set to get data for
    - `n`: number - Maximum number of data points to retrieve per metric

- Returns:
    - `timestamps_table`: table - Array of timestamps for each metric
    - `values_table`: table - Array of values for each metric

- Usage: Used to access historical metric data for analysis

- Example:

    ```
    local timestamps, values = clx_get_all_metrics_data_points(label_set_index, 2)
    if timestamps and values then
        for i, metric_name in ipairs(metricNames) do
            if values[i] and #values[i] > 0 then
                local last_value = values[i][#values[i]]
                -- Process the value
            end
        end
    end
    ```

###### clx_post_ufm_event(event_dictionary)

Posts a UFM external event and returns the response. (This is relevant in case UFM is running).

```
local response = clx_post_ufm_event(event_dictionary)
```

- Parameters:
    - `event_dictionary`: A table containing the event details to be posted. (See: [Trigger External Events](https://docs.nvidia.com/networking/display/ufmenterpriserestapiv61960/events+rest+api#src-3527213541_EventsRESTAPI-TriggerExternalEvents))
- Returns:
    - The UFM external event response if successful, or an error string if the operation fails.

###### clx_log_info(...)

Logs an informational message.

```
clx_log_info("Informational message %s %d", "Additional context", 123)
```

- **Parameters**:
    - `...`: Variable number of arguments to log. These can be strings, numbers, or other types that can be converted to strings.

###### clx_log_warning(...)

Logs a warning message.

```
clx_log_warning("Warning message %s %d", "Additional context", 456)
```

- **Parameters**:
    - `...`: Variable number of arguments to log.

###### clx_log_error(...)

Logs an error message.

```
clx_log_error("Error message %s %d", "Additional context", 789)
```

- **Parameters**:
    - `...`: Variable number of arguments to log.

###### clx_log_debug(...)

Logs a debug-level message, useful during development and troubleshooting.

```
clx_log_debug("Debugging details %s %d", "Additional context", 101112)
```

- **Parameters**:
    - `...`: Variable number of arguments to log.

###### Alternative Logging Functions

The following functions provide logging capabilities similar to Lua's `print()` function. They accept variadic arguments and automatically concatenate them into a single string for logging:

- `clx_log_print_info(...)`: Logs informational messages.
- `clx_log_print_warning(...)`: Logs warning messages.
- `clx_log_print_error(...)`: Logs error messages.
- `clx_log_print_debug(...)`: Logs debug-level messages.

**Expected Arguments**:

- These functions accept a variable number of arguments (`...`) without requiring modifiers for formatting.
- Arguments can be strings, numbers, or other types convertible to strings, and they are concatenated into a single log message.

###### Usage Example #1

Here's how you might use these logging functions within your Lua script:

```
function processDataPageCompleted()
  clx_log_info("Data page processing started with %s %s", #getMetricNames(), "metrics.")
end
```

###### Usage Example #2

Here's an updated example of how these functions should be used within the `processDataPageCompleted()` function:

```
function processDataPageCompleted()
  local metricNames = getMetricNames()
  local updatedMetrics = clx_get_updated_metrics_names(metricNames)
  for _, metric_name in ipairs(updatedMetrics) do
    for label_set_index, labels in clx_create_label_sets_iterator(metric_name, true) do
      local lastValues = clx_get_last_metric_values_by_index(metric_name, label_set_index, 5)
      -- Process the last 5 values and labels for this metric and label set
    end
  end
end
```

This example demonstrates the correct usage of the updated and new host application functions within `processDataPageCompleted()`. It shows how to:

1. Iterate over updated metrics and their label sets.
2. Retrieve the last 5 values for each metric and label set combination using the label set index.

###### Best Practices

Remember to call these functions only within `processDataPageCompleted()` to ensure access to the most recent and consistent metrics data.

1. It's recommended to return `true` from `processChangedMetricsOnly()` in most cases to receive only updated metrics data, improving efficiency.
2. Use `false` only when your script specifically needs to process all metrics on each data page completion, regardless of changes.
3. Ensure your script's logic can handle receiving and processing only a subset of metrics when this function returns `true`.
4. Be aware that returning `true` may result in receiving fewer metrics per processing cycle, but these metrics will always be the most recently updated ones.
5. Use `getMetricsCapacity()` to control memory usage and performance by limiting the number of stored metric values.
6. Use `processData()` to handle on-demand data processing tasks initiated via the HTTP API's *Run Script* command.
7. Ensure your script's logic can handle both regular data page processing and on-demand requests independently.
8. Be aware that `processData()` is called outside of regular processing cycles, so it should be designed for standalone execution.

#### HTTP REST API

##### List

- **Purpose**: Retrieves a list of available Lua scripts.

- **Method**: POST

- **Request Body**: A JSON object with the `scriptCommand` set to `"list"`.

    ```
    {
      "scriptCommand": "list"
    }
    ```

- **Response**: A JSON array containing the base file names (without path or extension) of the available Lua scripts.

##### Add

- **Purpose**: Submits a request to add a new Lua script to the system. The actual addition is performed at the earliest opportunity, typically at the beginning of the next incoming data page processing cycle.

- **Method**: POST

- **Request Body**: A JSON object with the `scriptCommand` set to `"add"`, `scriptName`, and `scriptContent`.

    ```
    {
      "scriptCommand": "add",
      "scriptName": "example_script", // Optional
      "scriptContent": "Lua script content here"
    }
    ```
    - If `scriptName` is provided, the script will be saved with that name to the directory containing your Lua scripts.
    - If `scriptName` is not provided (or empty), the script content will be saved to a temporary file. The lifecycle of such scripts will be tied to the RTA Exporter's lifecycle, meaning they will be automatically removed when the RTA Exporter terminates.

- **Response**: A success message indicating that the request has been queued for processing.

##### Remove

- **Purpose**: Submits a request to remove an existing and enabled Lua script from the system. The actual removal is performed at the earliest opportunity, typically at the beginning of the next incoming data page processing cycle.

- **Method**: POST

- **Request Body**: A JSON object with the `scriptCommand` set to `"remove"` and `scriptName`.

    ```
    {
      "scriptCommand": "remove",
      "scriptName": "example_script"
    }
    ```

    **Important**: Only enabled (active and running) Lua scripts that exist within the configured Lua scripts directory can be removed using this command. Attempts to remove scripts outside of this directory or scripts that are not enabled will be disregarded.

- **Response**: A success message indicating that the request has been queued for processing.

##### Run

- **Purpose**: Submits a request to execute a Lua script immediately. The script is executed directly.

- **Method**: POST

- **Request Body**: A JSON object with the `scriptCommand` set to `"run"`, optionally `scriptName`, and `scriptContent`.

    ```
    {
      "scriptCommand": "run",
      "scriptName": "example_script", // Optional
      "scriptContent": "Lua script content here"  // Used if scriptName is not provided
    }
    ```
    - If `scriptName` is provided, the existing script with that name will be executed.
    - If `scriptName` is not provided (or empty), the script content specified in `scriptContent` will be executed directly.

- **Response**: Returns the result of the `processData()` function execution if successful, or an error message if any error condition occurs during execution.

- **Note**: The Lua script must implement a function named `processData()` which is called by this `Run` request during execution. If this function is not present, execution will fail.

##### Reload Scripts

- **Purpose**: Submits a request to reload all Lua scripts from the configured scripts directory. This command does not perform reload immediately but queues it for execution at the earliest opportunity, typically at the beginning of the next incoming data page processing cycle.

- **Method**: POST

- **Request Body**: A JSON object with the `scriptCommand` set to `"reloadScripts"`.

    ```
    {
      "scriptCommand": "reloadScripts"
    }
    ```

- **Response**: A success message indicating that the reload request has been queued for processing, or an error message if any issue occurs during queuing.

##### Show Script Log

- **Purpose**: Retrieves the log entries for a specified Lua script.

- **Method**: POST

- **Request Body**: A JSON object with the `scriptCommand` set to `"log"` and `scriptName`.

    ```
    {
      "scriptCommand": "log",
      "scriptName": "example_script"
    }
    ```

- - **Important**: Only existing and enabled Lua scripts can be queried using this command. Attempts to query non-existent or disabled scripts will return an empty log.

- **Response**: A JSON object containing the log entries for the specified script, or an empty log if the script does not exist, is not enabled, or if there are no log entries.

##### Alternative Endpoints

In addition to the `/rta/lua/scripts/cmd` endpoint, the following endpoints provide a simpler way to perform common operations:

- Add script:

    ```
    curl -X POST http://localhost:$CLX_RTA_HTTP_PORT/rta/lua/script/add/example_script \ -H "Content-Type: text/plain" \ -d 'print("Hello, Lua!")'
    ```

- Remove script:

    ```
    curl -X DELETE http://localhost:$CLX_RTA_HTTP_PORT/rta/lua/script/remove/example_script
    ```

- Show script log:

    ```
    curl -X GET http://localhost:$CLX_RTA_HTTP_PORT/rta/lua/script/showlog/example_script
    ```

- Run script (by name):

    ```
    curl -X GET http://localhost:$CLX_RTA_HTTP_PORT/rta/lua/script/run/example_script
    ```

- Run script (with content):

    ```
    curl -X POST http://localhost:$CLX_RTA_HTTP_PORT/rta/lua/script/run \ -H "Content-Type: text/plain" \ -d 'function processData() print("Processing Data") end'
    ```

- List scripts:

    ```
    curl -X GET http://localhost:$CLX_RTA_HTTP_PORT/rta/lua/scripts/list
    ```

- Reload scripts:

    ```
    curl -X GET http://localhost:$CLX_RTA_HTTP_PORT/rta/lua/scripts/reload
    ```

##### Execution Timing

Commands like `add`, `remove`, and `reloadScripts` are not executed immediately. Instead, they are queued and performed at the earliest opportunity, typically at the beginning of the next incoming data page processing cycle. This ensures that script management operations do not interfere with ongoing data processing tasks. The `run` command executes scripts immediately.

##### Error Handling

- Invalid or Missing Command: If an unsupported `scriptCommand` is provided or if `scriptCommand` is not specified, the endpoint will return an error message indicating that the command is not recognized.
- Missing Arguments: If required arguments are missing for any command, the endpoint will return an error message specifying the missing fields.
- Script Existence: For the `add` command, if a script with the same name already exists, the endpoint will overwrite the existing script.
- Script Removal: For the `remove` command, if the specified script does not exist within the configured Lua scripts directory or is not enabled, the request will be disregarded without error.
- Script Execution: For the `run` command:
    - If execution fails due to missing or invalid code (e.g., missing `processData()` function), an error message will be returned.
- Script Reload Request:
    - If any issue occurs during queuing of reload requests (e.g., invalid configuration), an error message will be returned.

##### Security Considerations

- Authentication: Ensure that appropriate authentication mechanisms are in place to restrict access to this endpoint.
- Input Validation: Always validate the input data to prevent potential security vulnerabilities such as script injection.

##### Example Usage

- List scripts:

    ```
    curl -X POST http://localhost:1814/rta/lua/scripts/cmd \
            -H "Content-Type: application/json" \
            -d '{"scriptCommand": "list"}'
    ```

- Add script:

    ```
    curl -X POST http://localhost:1814/rta/lua/scripts/cmd \
            -H "Content-Type: application/json" \
            -d '{"scriptCommand": "add", "scriptName": "example", "scriptContent": "print(\"Hello, Lua!\")"}'
    ```

- Remove script:

    ```
    curl -X POST http://localhost:1814/rta/lua/scripts/cmd \
            -H "Content-Type: application/json" \
            -d '{"scriptCommand": "remove", "scriptName": "example"}
    ```

- Run script:

    ```
    curl -X POST http://localhost:$CLX_RTA_HTTP_PORT/rta/lua/scripts/cmd \
            -H "Content-Type: application/json" \
            -d '{"scriptCommand": "run", "scriptContent": "function processData() print(\"Processing Data\") end processData()"}'
    ```

- Reload scripts request:

    ```
    curl -X POST http://localhost:$CLX_RTA_HTTP_PORT/rta/lua/scripts/cmd \
          -H "Content-Type: application/json" \
          -d '{"scriptCommand": "reloadScripts"}'
    ```

- Show script log:

    ```
    curl -X POST http://localhost:1814/rta/lua/scripts/cmd \
            -H "Content-Type: application/json" \
            -d '{"scriptCommand": "log", "scriptName": "example"}
    ```

## Counterset and Fieldset Files

Counterset and fieldset files are configuration files used by DTS exporters to define which telemetry data fields to export and how to transform them. These files provide fine-grained control over data export, allowing you to select specific counters or fields and assign aliases for better readability.

They are primarily used by exporters to filter the telemetry data being exported.

The default folder for DTS counterset and fieldset files is: `/opt/mellanox/doca/services/telemetry/config/prometheus_configs/cset/`.

### Difference Between .cset and .fset Files

Internally, DTS uses two types of schemas: counters and events. Each provider defines its own schema type.

- Most DTS providers use the events schema, which corresponds to `.fset` files.
- A few providers (e.g., `sysfs`, `diagnostic_data_low_freq`) use the counters schema, which corresponds to `.cset` files.

The main difference:

- A `.cset` file is a flat list of counter names or patterns.
- An `.fset` file groups fields under specific event types, which add an additional layer of hierarchy.

Schemas can be viewed in the data folder or retrieved via the HTTP endpoint: `http://<host>:9100/management/schema`.

### Counterset (.cset) File Format

Counterset files follow a simple, comment-friendly key-value format. They support:

- Direct counter name selection
- Substring pattern matching
- Aliases for field renaming

```
# Lines starting with '#' are comments
# Select specific counters
port_xmit_bytes
_rcv_

# Field aliases
infiniband_link_downed_events=LinkDownedCounterExtended
infiniband_port_xmit_data_bytes=PortXmitDataExtended
normalized_cbw=normalized_CBW
```

### Fieldset (.fset) File Format

Fieldset files define event-specific fields grouped under event type headers:

```
[ethtool_event_*]
rx_queue_0_xdp_packets
rx_queue_1_xdp_packets
tx_queue_0_xdp_packets

[dcgm_events_gpu]
DCGM_FI_DEV_GPU_TEMP
DCGM_FI_DEV_GPU_UTIL
DCGM_FI_DEV_MEM_CLOCK
```

### Best Practices

File organization:

- Use descriptive filenames that reflect the file's purpose
- Group related counters or fields together
- Apply consistent naming conventions

Performance considerations:

- Keep files reasonably sized to avoid overhead
- Use patterns to minimize manual effort
- Cache frequently used configurations when possible

Maintainability:

- Add comments to clarify complex patterns or logic
- Use consistent formatting and indentation
- Document custom patterns or transformations

Testing:

- Start with small datasets
- Validate that patterns match expected fields
- Check the exported data format and structure

Security:

- Avoid exposing sensitive information in field names
- Use aliases to mask internal names if needed
- Set appropriate file and directory permissions

### Common Issues

- Files not found: Check file paths and permissions.
- Fields not exported: Ensure the fields exist in the data schema and are referenced in the configuration.
- Performance issues: Review file size and pattern complexity.

## DOCA Privileged Executor

When running on a BlueField, the DOCA Privileged Executer (DPE) is a daemon that enables specific DOCA services, including DTS, to access BlueField information that would otherwise be inaccessible from a container due to technology limitations or restricted permissions. By granting access to privileged system information, DPE enriches the data collected by DTS, providing additional insights and metrics. However, DTS can still operate independently without DPE, as the daemon is disabled by default.

DPE is available on Debian based operation systems only.

### DPE Usage

DPE is controlled by systemd, and can be used as follows:

- To check DPE status:

    ```
    sudo systemctl status dpe
    ```

- To start DPE:

    ```
    sudo systemctl start dpe
    ```

- To stop DPE:

    ```
    sudo systemctl stop dpe
    ```

DPE logs can be found in `/var/log/doca/telemetry/dpe.log`.

### DPE Configuration File

DPE can be configured by the user. This section covers the syntax and implications of its configuration file.

The DPU telemetry collected by DTS does not require for this configuration file to be used.

The DPE configuration file allows users to define the set of commands that DPE should support. This may be done by passing the `-f` option in the following line of `/etc/systemd/system/dpe.service`:

```
ExecStart=/opt/mellanox/doca/services/telemetry/dpe/bin/dpeserver -vvv
```

To use the configuration file:

```
ExecStart=/opt/mellanox/doca/services/telemetry/dpe/bin/dpeserver -vvv -f /path/to/dpe_config.ini
```

The configuration file supports the following sections:

- `[server]` - list of key=value lines for general server configuration. Allowed keys: `socket`.
- `[commands]` - list of bash command lines that are not using custom RegEx
- `[commands_regex]` - list of bash command lines that are using custom RegEx
- `[regex_macros]` - custom RegEx definitions used in the `commands_regex` section

Consider the following example configuration file:

```
[server]
socket=/tmp/dpe.sock

[commands]
hostname
cat /etc/os-release

[commands_regex]
crictl inspect $HEXA       # resolved as "crictl inspect [a-f0-9]+"
lspci $BDF                 # resolved as "lspci ([0-9a-f]{4}\:|)[0-9a-f]{2}\:[0-9a-f]{2}\.[0-9a-f]"

[regex_macros]
HEXA=[a-f0-9]+
BDF=([0-9a-f]{4}\:|)[0-9a-f]{2}\:[0-9a-f]{2}\.[0-9a-f]
```

DPE is shipped with a preconfigured file that matches the commands used by the standalone DTS version included in the same DOCA installation. The file is located in `/opt/mellanox/doca/services/telemetry/dpe/etc/dpe_config.ini`.

Using a DPE configuration file allows for a fine-grained control over the interface exposed by it to the rest of the DOCA services. However, even when using the pre-supplied configuration file mentioned above, one should remember that it has been configured to match a fixed DTS version. That is, replacing the standalone DTS version with a new one downloaded from NGC means that the used configuration file might not cover additional features added in the new DTS version.

## Troubleshooting

On top of the Troubleshooting section in the [NVIDIA DOCA Container Deployment Guide](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-container-deployment-guide), here are additional troubleshooting tips for DTS:

- For general troubleshooting, refer to the [DOCA Troubleshooting](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-troubleshooting).
- If the pod's state fails to be marked as "Ready", refer to `/var/log/syslog`.
- If a wrong hostname is set in the `source`/`source_id` label of DTS exports, this may indicate that the container is not running on the host network. In such cases, usually the hostname is based on the container name `doca-telemetry`. To fix this, update the docker command/YAML file accordingly.

## Release Notes

### New Features

- The `diagnostic_data_low_freq` provider supports per-counter labels in YAML configuration files.
- The PHY provider supports the complete telemetry surface exposed by the installed DOCA Telemetry PHY API and optional filtering with `phy-fieldset-file`.
- The DOCA PCC implementation is the default `ppcc_eth` provider. It supports firmware-exposed histograms and application-aware counter groups. The MFT/MST implementation remains available as `ppcc_eth_legacy`.
- Level-label `[source_id_mapping]` entries support PCI device mappings for metrics received from DOCA Telemetry Exporter applications.
- DTS can write logs to both its log stream and host syslog when `syslog-and-stream=true`.

### Improvements / Changes

- Default configuration changes (will not affect existing config folders)
    - Add `pci` label with the PCI address of networking devices. This can be a global label to correlate between different device names.
    - Convert the sysfs ethernet counters to place the interface under an `if` label instead of a metric name prefix.
- DOCA Telemetry Exporter applications streaming in IPC - Convert the application’s `source_id` to `app_source_id`, and DTS will assign the hostname under `source_id`. This is required from a cluster perspective to correlate application with the host they run on.
- `amber` provider uses the in-process MFT SDK implementation and `fwctl` device access by default. The previous `mlxlink_ext` implementation remains available as legacy mode.
- Adaptive Retx uses the general DTS `update` interval when `apt-retx-sample-period-nsec` is not configured.
- The standard DTS configuration requests an open-file soft limit of 8192.
- The Prometheus exporter no longer provides the legacy RPE collection endpoints `/collection/*` and `/json/get_collection/*`.
- External Amber collection of `Phy_Received_Bits` requires MFT 4.38 or later.

### Bug Fixes

- Fixed `ethtool` provider initialization failure when ethtool fails on a single device.
- Amber provider:
    - Fixed `amber` sending stale metric values instead of gaps when it is unable to collect current ones.
    - Fixed Amber initialization in `fwctl`-only and MST/`mlxlink_ext` environments.
    - Fixed the enum-name mapping for the NVHost Amber metrics `nvhost_interface_phy_link_down_opcode` and `nvhost_interface_phy_mngr_fsm_state`.
- Added error reporting when the `remote-write-receiver` hostname cannot be resolved.
- Fixed filtering of OVS telemetry received through IPC.
- PPCC provider:
    - PPCC collection recovers automatically after transient read failures.
    - Resolved duplicate ZTR RTTCC metric names.
    - Prevented PPCC collection attempts and related errors on non-Ethernet devices.
- Exported `hw_lifespan` as a gauge.
- User-defined `plane` level labels are supported.
- `/json/metrics` returns separate objects for individual interfaces.
- Storage-provider `scope_path` values longer than 49 characters are no longer truncated.
- Prevented duplicate Adaptive Retx schema registration.
- Added the missing hostname attribute to OVS and XPlane metrics.
- Restored missing NUMA labels on supported device metrics.
- Fixed a shutdown double free when Prometheus labels are configured.
- Prevented the `pod_resources` provider from aborting on file-descriptor exhaustion.
- Corrected cumulative DCGM metric types to Prometheus counters and OpenTelemetry monotonic sums.
- Fixed Adaptive Retx and RDMA Notifications processing when the backlog size is a multiple of 256.

### Known issues

- Deployments with many sampled devices, multiple providers, or unusually large numbers of platform files may still exhaust available file descriptors. DTS requests a soft limit of `8192` by default, but this request is capped by the container's hard `RLIMIT_NOFILE` and may be insufficient for unusually dense deployments. Increase the container hard limit and `nofile-limit` together when needed.
