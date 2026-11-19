import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { pathToFileURL } from 'node:url';
const sourceRoot = process.env.FANLAB_RENDERER_SOURCE;
if (!sourceRoot) throw new Error('Set FANLAB_RENDERER_SOURCE to the source renderer checkout; bundled assets do not require re-export.');
const threeRoot = path.join(sourceRoot, 'node_modules/three');
const { GLTFLoader } = await import(pathToFileURL(path.join(threeRoot, 'examples/jsm/loaders/GLTFLoader.js')));
const { MeshoptDecoder } = await import(pathToFileURL(path.join(threeRoot, 'examples/jsm/libs/meshopt_decoder.module.js')));
const THREE = await import(pathToFileURL(path.join(threeRoot, 'build/three.module.js')));
const source = path.join(sourceRoot, 'src/strike/shared/components/3dworld/features/skeleton/assets/model3.meshopt.glb');
const destination = path.resolve('Vendor/kinatrax-display-v1');
const raw = fs.readFileSync(source);
const sha = data => crypto.createHash('sha256').update(data).digest('hex');
if (sha(raw) !== '66ae29e7f9538b5c0ab62eff59d051272690953f848d4012f2f195dd2048cc65') throw new Error('Unexpected source asset');
globalThis.self = globalThis;
const loader = new GLTFLoader().setMeshoptDecoder(MeshoptDecoder);
const gltf = await loader.parseAsync(raw.buffer.slice(raw.byteOffset,raw.byteOffset+raw.byteLength), '');
const chunks = [], meshes = []; let byteOffset = 0;
function append(array) { const data = Buffer.from(array.buffer, array.byteOffset, array.byteLength); const offset = byteOffset; chunks.push(data); byteOffset += data.length; return { offset, byteLength:data.length, sha256:sha(data) }; }
gltf.scene.traverse(mesh => {
 if (!mesh.isMesh) return;
 const geometry = mesh.geometry;
 const positions = new Float32Array(geometry.attributes.position.count*3), normals = new Float32Array(positions.length);
 for (let i=0;i<positions.length/3;i++) {
   positions.set([geometry.attributes.position.getX(i),geometry.attributes.position.getY(i),geometry.attributes.position.getZ(i)],i*3);
   normals.set([geometry.attributes.normal.getX(i),geometry.attributes.normal.getY(i),geometry.attributes.normal.getZ(i)],i*3);
 }
 const indices = new Uint32Array(geometry.index ? geometry.index.count : positions.length/3);
 for (let i=0;i<indices.length;i++) indices[i] = geometry.index ? geometry.index.getX(i) : i;
 geometry.computeBoundingBox();
 meshes.push({name:mesh.name,vertexCount:positions.length/3,indexCount:indices.length,positions:append(positions),normals:append(normals),indices:append(indices),bounds:[geometry.boundingBox.min.toArray(),geometry.boundingBox.max.toArray()],originalNodeQuaternion:mesh.quaternion.toArray()});
});
const binary = Buffer.concat(chunks);
fs.writeFileSync(path.join(destination,'KinaTraxDisplay.bin'),binary);
fs.writeFileSync(path.join(destination,'KinaTraxDisplay.json'),JSON.stringify({source,sourceSHA256:sha(raw),sourceNodeCount:27,meshCount:meshes.length,binarySHA256:sha(binary),note:'Exact decoded mesh positions, normals and indices. No simplification, axis conversion, or baked default node rotations. Native display follows the existing renderer, which replaces node rotation.',meshes},null,2)+'\n');
// Independent Three.js reference for the source Euler conversion, including raw non-orthonormal coefficients.
const phone = JSON.parse(fs.readFileSync('validation/motion6-phone-swings/Swing-ACB86B9F-00C7-4CEB-B487-C7E2B071A927.motion.json'));
const cases = [];
for (const [frame,joint] of [[0,7],[0,5],[100,17],[250,12],[400,2]]) {
 const r=phone.bases.slice(frame*234+joint*9,frame*234+joint*9+9);
 const matrix = new THREE.Matrix4().set(r[0],r[1],r[2],0,r[3],r[4],r[5],0,r[6],r[7],r[8],0,0,0,0,1);
 const euler = new THREE.Euler().setFromRotationMatrix(matrix,'XYZ');
 const rotation = new THREE.Matrix4().makeRotationFromEuler(euler);
 cases.push({frame,joint,raw:r,euler:[euler.x,euler.y,euler.z],rotationColumnMajor:rotation.elements});
}
fs.writeFileSync('FanLabTests/Fixtures/kinatrax-display-reference.json',JSON.stringify({sourceConvention:'Three.js Euler XYZ extraction as used by kinatraxFrameUpdater.js; display conversion only',cases},null,2)+'\n');
console.log(JSON.stringify({meshes:meshes.length,bytes:binary.length,sha256:sha(binary)}));
