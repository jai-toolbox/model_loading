/*
poses retain every node, including non-joint ancestors between bones. joint
indices remain in the skin's original order, as required by JOINTS_n.
*/
Gltf_Pose :: struct {
    parents: [..] int;
    local_transforms: [..] Matrix4;
    world_transforms: [..] Matrix4;
    valid: bool;
}

deinit :: (pose: *Gltf_Pose) {
    array_free(pose.parents);
    array_free(pose.local_transforms);
    array_free(pose.world_transforms);
    pose.* = .{};
}

gltf_pose_evaluate_node :: (pose: *Gltf_Pose, index: int, states: [] u8) -> bool {
    if states[index] == 2 return true;
    if states[index] == 1 return false;
    states[index] = 1;
    world := pose.local_transforms[index];
    parent := pose.parents[index];
    if parent >= 0 {
        if !gltf_pose_evaluate_node(pose, parent, states) return false;
        world = pose.world_transforms[parent] * world;
    }
    pose.world_transforms[index] = world;
    states[index] = 2;
    return true;
}

evaluate_gltf_pose :: (pose: *Gltf_Pose) -> bool {
    states: [..] u8;
    array_resize(*states, pose.parents.count);
    defer array_free(states);
    pose.valid = false;
    for index: 0..pose.parents.count - 1 {
        if !gltf_pose_evaluate_node(pose, index, states) return false;
    }
    pose.valid = true;
    return true;
}

build_gltf_default_pose :: (gltf: *Gltf_Data) -> Gltf_Pose {
    pose: Gltf_Pose;
    array_resize(*pose.parents, gltf.all_nodes.count);
    array_resize(*pose.local_transforms, gltf.all_nodes.count);
    array_resize(*pose.world_transforms, gltf.all_nodes.count);
    for *parent: pose.parents parent.* = -1;
    for node, index: gltf.all_nodes {
        pose.local_transforms[index] = gltf_node_local_transform(*node);
        for child: node.children {
            if child < 0 || child >= gltf.all_nodes.count || pose.parents[child] >= 0 {
                return pose;
            }
            pose.parents[child] = index;
        }
    }
    evaluate_gltf_pose(*pose);
    return pose;
}

/*
skin matrices map the stored bind geometry into the mesh node's local space.
the renderer then applies that node's transform once, like any other object.
*/
gltf_skin_matrices :: (
    gltf: *Gltf_Data, pose: *Gltf_Pose, mesh_node_index: int,
) -> (matrices: [..] Matrix4, ok: bool) {
    matrices: [..] Matrix4;
    if !pose.valid || mesh_node_index < 0 || mesh_node_index >= gltf.all_nodes.count {
        return matrices, false;
    }
    skin_index := gltf.all_nodes[mesh_node_index].skin_index;
    if skin_index < 0 || skin_index >= gltf.all_skins.count return matrices, false;
    skin := *gltf.all_skins[skin_index];
    invertible, world_to_mesh := inverse(pose.world_transforms[mesh_node_index]);
    if !invertible return matrices, false;
    inverse_binds := read_accessor_as_matrix4_array(gltf, skin.inverse_bind_matrices);
    defer array_free(inverse_binds);
    if skin.inverse_bind_matrices >= 0 && inverse_binds.count != skin.joints.count {
        return matrices, false;
    }
    for joint_node, index: skin.joints {
        if joint_node < 0 || joint_node >= pose.world_transforms.count {
            array_free(matrices);
            return matrices, false;
        }
        inverse_bind := Matrix4_Identity;
        if index < inverse_binds.count inverse_bind = inverse_binds[index];
        array_add(*matrices, world_to_mesh * pose.world_transforms[joint_node] * inverse_bind);
    }
    return matrices, true;
}

/*
accumulate all JOINTS_n/WEIGHTS_n sets before normalizing. normals use the
inverse transpose of the blended matrix, including nonuniform bone scales.
*/
apply_gltf_primitive_skin :: (
    gltf: *Gltf_Data, primitive: *Gltf_Primitive, matrices: [] Matrix4,
    positions: [] Vector3, normals: [] Vector3,
) -> bool {
    if primitive.joints_accessors.count != primitive.weights_accessors.count ||
       primitive.joints_accessors.count == 0 return false;
    blended: [..] Matrix4;
    totals: [..] float32;
    array_resize(*blended, positions.count);
    array_resize(*totals, positions.count);
    defer array_free(blended);
    defer array_free(totals);
    for joint_accessor, set_index: primitive.joints_accessors {
        weight_accessor := primitive.weights_accessors[set_index];
        if joint_accessor < 0 && weight_accessor < 0 continue;
        if joint_accessor < 0 || weight_accessor < 0 return false;
        joints := read_accessor_as_u32x4_array(gltf, joint_accessor);
        weights := read_accessor_as_f32x4_array(gltf, weight_accessor);
        defer array_free(joints);
        defer array_free(weights);
        if joints.count != positions.count || weights.count != positions.count return false;
        for vertex: 0..positions.count - 1 {
            for influence: 0..3 {
                weight := weights[vertex][influence];
                if weight <= 0 continue;
                joint := joints[vertex][influence];
                if joint >= matrices.count return false;
                for row: 0..3 for column: 0..3 {
                    blended[vertex].coef[row][column] += matrices[joint].coef[row][column] * weight;
                }
                totals[vertex] += weight;
            }
        }
    }
    for vertex: 0..positions.count - 1 {
        if totals[vertex] <= 0 continue;
        matrix := blended[vertex];
        for row: 0..3 for column: 0..3 matrix.coef[row][column] /= totals[vertex];
        positions[vertex] = transform_point(matrix, positions[vertex]);
        if vertex >= normals.count continue;
        invertible, inverse_matrix := inverse(matrix);
        normal_matrix := ifx invertible then transpose(inverse_matrix) else matrix;
        normal := transform_vector(normal_matrix, normals[vertex]);
        if length_squared(normal) > 0.000000000001 normals[vertex] = normalize(normal);
    }
    return true;
}
