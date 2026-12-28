import { onBeforeUnmount, onMounted, watch } from 'vue';
import { useRoute, useRouter } from 'vue-router';
import { useRelayStore } from '../stores/relay';

export function useWorkspaceSession(desktop = false) {
  const route = useRoute();
  const router = useRouter();
  const relay = useRelayStore();
  const workspacePath = route.path;

  function openSession(sessionId?: string): void {
    if (route.path !== workspacePath) return;
    void router.replace({
      path: workspacePath,
      query: { ...route.query, session: sessionId },
      hash: route.hash,
    });
  }

  watch([
    () => route.query.session,
    () => relay.sessionsLoaded,
    () => relay.sessions.some(session => session.id === route.query.session),
  ], ([requested, loaded, exists]) => {
    if (route.path !== workspacePath || !loaded) return;
    if (typeof requested === 'string' && exists) {
      if (relay.selectedSessionId !== requested) void relay.selectSession(requested);
    } else {
      relay.clearSessionSelection();
      if (requested !== undefined) openSession();
    }
  });

  onMounted(() => void relay.initialize(desktop));
  onBeforeUnmount(() => relay.stop());

  return { relay, openSession };
}
