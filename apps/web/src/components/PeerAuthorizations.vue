<script setup lang="ts">
import { computed, onMounted, ref, watch } from 'vue';
import type { PeerGrant, PeerManagementSnapshot } from '@termrelay/contracts';

const snapshot = ref<PeerManagementSnapshot>({ devices: [], grants: [] });
const requestedDevice = new URLSearchParams(window.location.search).get('peerDevice');
const controllerId = ref('');
const hostId = ref('');
const workspaceId = ref('');
const busy = ref(false);
const error = ref('');
const loaded = ref(false);
const hostsByController = computed(() => {
  const devices = snapshot.value.devices;
  const hosts = devices.filter(device => device.kind === 'mac' && device.workspaces.length);
  return new Map(devices.map(controller => [controller.id, hosts.filter(host =>
    host.deviceId !== controller.deviceId &&
    (!controller.allowedDeviceIds || controller.allowedDeviceIds.includes(host.deviceId)),
  )]));
});
const controllerOptions = computed(() => snapshot.value.devices.filter(device => hostsByController.value.get(device.id)?.length));
const hostOptions = computed(() => hostsByController.value.get(controllerId.value) ?? []);
const workspaces = computed(() => hostOptions.value.find(device => device.id === hostId.value)?.workspaces ?? []);

watch(hostOptions, hosts => {
  if (!hosts.some(host => host.id === hostId.value)) hostId.value = hosts[0]?.id ?? '';
});
watch(workspaces, options => {
  if (!options.some(workspace => workspace.id === workspaceId.value)) workspaceId.value = options[0]?.id ?? '';
});

async function request<T>(path = '', method = 'GET', body?: object): Promise<T> {
  const response = await fetch('/api/peer-authorizations' + path, {
    method,
    cache: 'no-store',
    ...(method !== 'GET' ? { headers: { 'X-TermRelay-Settings': '1', ...(body ? { 'Content-Type': 'application/json' } : {}) } } : {}),
    ...(body ? { body: JSON.stringify(body) } : {}),
  });
  if (response.status === 403) throw new Error('请直接打开局域网 Server 的设置页面，或使用批准设备公网授权的账号登录。');
  if (!response.ok) {
    const result = await response.json().catch(() => ({})) as { message?: string };
    throw new Error(result.message ?? `读取授权失败（HTTP ${response.status}）`);
  }
  return response.json() as Promise<T>;
}

async function update(operation?: () => Promise<unknown>) {
  if (busy.value) return;
  busy.value = true;
  error.value = '';
  try {
    await operation?.();
    snapshot.value = await request<PeerManagementSnapshot>();
    if (!controllerOptions.value.some(device => device.id === controllerId.value)) {
      const requestedController = controllerOptions.value.find(device => device.deviceId === requestedDevice);
      const controllerForRequestedHost = controllerOptions.value.find(device =>
        hostsByController.value.get(device.id)?.some(host => host.deviceId === requestedDevice));
      controllerId.value = requestedController?.id ?? controllerForRequestedHost?.id ?? controllerOptions.value[0]?.id ?? '';
      if (!requestedController && controllerForRequestedHost) {
        hostId.value = hostOptions.value.find(host => host.deviceId === requestedDevice)?.id ?? '';
      }
    }
    loaded.value = true;
  } catch (reason) {
    error.value = reason instanceof Error ? reason.message : '跨网授权操作失败。';
  } finally {
    busy.value = false;
  }
}

async function approve() {
  const controller = snapshot.value.devices.find(device => device.id === controllerId.value);
  const host = hostOptions.value.find(device => device.id === hostId.value);
  const workspace = workspaces.value.find(item => item.id === workspaceId.value);
  if (!controller || !host || !workspace ||
    !window.confirm(`允许「${controller.name}」控制「${host.name}」上的「${workspace.name}」工作区？`)) return;
  await update(() => request('', 'POST', { controllerId: controller.id, hostId: host.id, workspaceId: workspace.id }));
}

async function revoke(grant: PeerGrant) {
  if (!window.confirm(`撤销「${grant.controller.name}」对「${grant.host.name}」的「${grant.workspaceName}」工作区授权？`)) return;
  await update(() => request('/' + encodeURIComponent(grant.id), 'DELETE'));
}

onMounted(async () => {
  await update();
  if (window.location.hash === '#peer-authorizations') document.getElementById('peer-authorizations')?.scrollIntoView();
});
</script>

<template>
  <section id="peer-authorizations" class="peer-settings" aria-labelledby="peer-settings-title" tabindex="-1">
    <header>
      <div>
        <h2 id="peer-settings-title">设备跨网授权</h2>
        <p>控制端和被控 Mac 可以分别登记，再在这里批准工作区。</p>
      </div>
      <button type="button" :disabled="busy" @click="update()">刷新</button>
    </header>
    <p v-if="error" class="peer-error" role="alert">{{ error }}</p>
    <p v-else-if="busy && !loaded" role="status">正在读取设备…</p>
    <p v-else-if="loaded && !controllerOptions.length">暂无可授权的设备组合。请登记控制端，并在目标 Mac 添加工作区。使用掌机时，请在「掌机授权」里确认目标 Mac 已获准访问。</p>
    <ul v-if="snapshot.devices.length" aria-label="已登记设备">
      <li v-for="device in snapshot.devices" :key="device.id">
        <div><strong>{{ device.name }}<template v-if="device.deviceId === requestedDevice">（当前设备）</template></strong>
          <small>{{ device.kind === 'cardputer' ? '掌机' : 'Mac' }} · {{ device.deviceId.slice(0, 8) }}</small>
        </div>
      </li>
    </ul>
    <form v-if="controllerOptions.length" @submit.prevent="approve">
      <label>控制端<select v-model="controllerId" :disabled="busy">
        <option v-for="device in controllerOptions" :key="device.id" :value="device.id">{{ device.name }} · {{ device.kind === 'cardputer' ? '掌机' : 'Mac' }} · {{ device.deviceId.slice(0, 8) }}</option>
      </select></label>
      <label>被控端<select v-model="hostId" :disabled="busy">
        <option v-for="device in hostOptions" :key="device.id" :value="device.id">{{ device.name }} · {{ device.deviceId.slice(0, 8) }}</option>
      </select></label>
      <label>工作区<select v-model="workspaceId" :disabled="busy">
        <option v-for="workspace in workspaces" :key="workspace.id" :value="workspace.id">{{ workspace.name }}</option>
      </select></label>
      <button type="submit" class="approve" :disabled="busy || !workspaceId">授权</button>
    </form>
    <ul v-if="snapshot.grants.length" aria-label="现有跨网授权">
      <li v-for="grant in snapshot.grants" :key="grant.id">
        <div><strong>{{ grant.controller.name }} → {{ grant.host.name }}</strong><small>{{ grant.workspaceName }}</small></div>
        <button type="button" :disabled="busy" @click="revoke(grant)">撤销</button>
      </li>
    </ul>
  </section>
</template>

<style scoped>
.peer-settings { grid-column: 1 / -1; padding: 20px; border: 1px solid #27313d; border-radius: 14px; background: #10161d; }
header, li { display: flex; align-items: center; justify-content: space-between; gap: 12px; }
h2 { margin: 0 0 6px; font-size: 15px; }
p, small, label { color: #a3b1bf; font-size: 13px; }
.peer-error { margin-block: 10px; color: #ffb4b4; }
form { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)) auto; align-items: end; gap: 12px; margin-top: 16px; }
label { display: grid; gap: 6px; min-width: 0; }
button, select { min-height: 36px; min-width: 0; padding: 6px 10px; border: 1px solid #344251; border-radius: 7px; color: inherit; background: #19222c; }
button { cursor: pointer; }
button:disabled { opacity: .55; cursor: default; }
button:focus-visible, select:focus-visible { outline: 2px solid #72e0a5; outline-offset: 2px; }
.approve { color: #0b2015; background: #72e0a5; border-color: #72e0a5; font-weight: 650; }
ul { margin: 16px 0 0; padding: 0; list-style: none; }
li { padding-block: 10px; border-top: 1px solid #27313d; overflow-wrap: anywhere; }
li small { display: block; }
@media (max-width: 640px) { form { grid-template-columns: minmax(0, 1fr); } }
</style>
