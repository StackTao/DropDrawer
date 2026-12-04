// 3D models (glTF/GLB, STL, OBJ) with orbit controls. Three.js is the pinned
// module this server already serves; the loaders come from three-addons.mjs.
// Only self-contained files work: references to other files are not fetched.
const assets = new URL("./", import.meta.url).href;
const THREE_URL = "/api/preview/three-0.160.0.js";

function external(url) {
  return !/^(data|blob):/i.test(url);
}

async function loadObject(THREE, addons, blob, ext) {
  if (ext === "stl") {
    const geometry = new addons.STLLoader().parse(await blob.arrayBuffer());
    if (!geometry.hasAttribute("normal")) geometry.computeVertexNormals();
    const material = new THREE.MeshStandardMaterial({
      color: 0xb8c4d6, metalness: 0.1, roughness: 0.6, vertexColors: geometry.hasAttribute("color"),
      side: THREE.DoubleSide,
    });
    return new THREE.Mesh(geometry, material);
  }
  if (ext === "obj") {
    const object = new addons.OBJLoader().parse(await blob.text());
    object.traverse(child => {
      if (child.isMesh) child.material = new THREE.MeshStandardMaterial({ color: 0xb8c4d6, roughness: 0.6 });
    });
    return object;
  }
  // glTF files may point at other files; those are never requested.
  const manager = new THREE.LoadingManager();
  manager.setURLModifier(url => external(url) ? "data:," : url);
  const gltf = await new addons.GLTFLoader(manager).parseAsync(await blob.arrayBuffer(), "");
  return gltf.scene;
}

/** Centers the model; returns the radius of its bounding sphere. */
function centerObject(THREE, object) {
  const box = new THREE.Box3().setFromObject(object);
  if (box.isEmpty()) throw new Error("Empty model");
  object.position.sub(box.getCenter(new THREE.Vector3()));
  return Math.max(box.getSize(new THREE.Vector3()).length() / 2, 1e-6);
}

/** Frames a model of `radius` in the camera's current aspect ratio. */
function fitCamera(THREE, camera, controls, radius) {
  const vertical = THREE.MathUtils.degToRad(camera.fov) / 2;
  const horizontal = Math.atan(Math.tan(vertical) * camera.aspect);
  const distance = radius / Math.sin(Math.min(vertical, horizontal)) * 1.1;
  camera.near = distance / 1000;
  camera.far = distance + radius * 20;
  camera.position.copy(new THREE.Vector3(1.4, 0.9, 1.8).normalize().multiplyScalar(distance));
  camera.updateProjectionMatrix();
  controls.target.set(0, 0, 0);
  controls.update();
  controls.saveState();
}

function dispose(object) {
  object.traverse(child => {
    child.geometry?.dispose();
    for (const material of [].concat(child.material || [])) {
      for (const value of Object.values(material)) if (value && value.isTexture) value.dispose();
      material.dispose();
    }
  });
}

/** Shows the model in `blob` (extension `ext`) in `root`. */
export async function showModel(root, blob, { ext, t, signal }) {
  const [THREE, addons] = await Promise.all([import(THREE_URL), import(assets + "three-addons.mjs")]);
  if (signal.aborted) return;
  const canvas = document.createElement("canvas");
  let renderer;
  try {
    renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: true, powerPreference: "low-power" });
  } catch {
    throw new Error(t.webglUnavailable);
  }
  const object = await loadObject(THREE, addons, blob, ext);
  if (signal.aborted) { renderer.dispose(); return; }
  renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
  const scene = new THREE.Scene();
  scene.add(new THREE.HemisphereLight(0xffffff, 0x445066, 2.4));
  const camera = new THREE.PerspectiveCamera(45, 1, 0.1, 1000);
  const light = new THREE.DirectionalLight(0xffffff, 2);
  camera.add(light);
  scene.add(camera, object);
  const controls = new addons.OrbitControls(camera, canvas);
  controls.enableDamping = true;
  const radius = centerObject(THREE, object);

  const stage = document.createElement("div");
  stage.className = "model-stage";
  stage.append(canvas);
  const bar = document.createElement("div");
  bar.className = "viewer-bar model-bar";
  const reset = document.createElement("button");
  reset.type = "button";
  reset.textContent = t.resetView;
  reset.onclick = () => controls.reset();
  const hint = document.createElement("span");
  hint.className = "model-hint";
  hint.textContent = t.modelHint;
  bar.append(reset, hint);
  root.className = "model-view";
  root.replaceChildren(stage, bar);

  const resize = () => {
    const { clientWidth: width, clientHeight: height } = stage;
    if (!width || !height) return;
    renderer.setSize(width, height, false);
    camera.aspect = width / height;
    camera.updateProjectionMatrix();
  };
  const observer = new ResizeObserver(resize);
  observer.observe(stage);
  resize();
  fitCamera(THREE, camera, controls, radius);
  renderer.setAnimationLoop(() => {
    controls.update();
    renderer.render(scene, camera);
  });
  signal.addEventListener("abort", () => {
    observer.disconnect();
    renderer.setAnimationLoop(null);
    controls.dispose();
    dispose(object);
    renderer.dispose();
    renderer.forceContextLoss();
  }, { once: true });
}
