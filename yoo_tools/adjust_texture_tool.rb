# frozen_string_literal: true

module Yoo_Tools
  # Interactive two-phase UV-copy tool.
  #
  # Phase 1 – pick SOURCE face  : reads UV axes + scale in world space.
  # Phase 2 – pick TARGET face(s): applies matching UV, snapping the texture
  #            origin to the shared (or nearest) edge for seamless continuity.
  #
  # Supports:
  #   • Parallel faces (same / opposite normals)
  #   • Perpendicular faces (UV axes projected onto target plane)
  #   • Cross-context picks (faces inside groups / components)
  #   • Pre-selection: select target faces first, activate tool, click source
  #
  # rubocop:disable Metrics/ClassLength, Metrics/MethodLength, Metrics/AbcSize,
  #   Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity,
  #   Naming/MethodName, Naming/MethodParameterName,
  #   SketchupSuggestions/Compatibility
  class AdjustTextureTool
    OVERLAY_OFFSET_X = 14
    OVERLAY_OFFSET_Y = 14
    OVERLAY_PADDING_X = 10
    OVERLAY_PADDING_Y = 6
    FONT_SIZE = 11
    CURSOR_PENCIL = 632

    @@cursor_texture_id = nil

    # ------------------------------------------------------------------
    # Initialise
    # ------------------------------------------------------------------

    def initialize
      @mouse_x       = 0
      @mouse_y       = 0
      @ip            = Sketchup::InputPoint.new
      @state         = :pick_source      # :pick_source | :pick_target
      @source_data   = nil               # Hash set by store_source_data
      @hover_face    = nil
      @hover_path    = nil
      @preselected   = []                # target faces chosen before tool activation
    end

    # ------------------------------------------------------------------
    # SketchUp Tool callbacks
    # ------------------------------------------------------------------

    def activate
      model = Sketchup.active_model
      @preselected = collect_preselected_faces(model.selection)
      reset_state
      update_status
      model.active_view.invalidate
    end

    def deactivate(view)
      Sketchup.status_text = ''
      @source_data  = nil
      @hover_face   = nil
      @hover_path   = nil
      view&.invalidate
    end

    def suspend(view)
      view&.invalidate
    end

    def resume(_view)
      update_status
      Sketchup.active_model.active_view.invalidate
    end

    def onCancel(_reason, view)
      if @state == :pick_target
        reset_state
        update_status
        view.invalidate
      else
        view.model.select_tool(nil)
      end
    end

    def onMouseMove(_flags, x, y, view)
      @mouse_x = x
      @mouse_y = y
      @ip.pick(view, x, y)
      @hover_face, @hover_path = pick_face_and_path(view, x, y)
      view.tooltip = @ip.tooltip if @ip.valid? && @ip.display?
      view.invalidate
    end

    def onLButtonDown(flags, x, y, view)
      @ip.pick(view, x, y)
      face, path = pick_face_and_path(view, x, y)
      unless face&.valid?
        UI.beep
        return
      end

      case @state
      when :pick_source
        handle_pick_source(face, path, view)
      when :pick_target
        # Ctrl+click: pick new source face (chain mode)
        if flags & 8 != 0  # MK_CONTROL
          handle_pick_source(face, path, view)
        # Shift+click: apply to all currently selected faces
        elsif flags & 4 != 0  # MK_SHIFT
          apply_to_selection(view)
        else
          handle_pick_target(face, path, view)
        end
      end
    end

    def onSetCursor
      UI.set_cursor(cursor_id)
    rescue StandardError
      nil
    end

    def draw(view)
      @ip.draw(view) if @ip.display?
      draw_hover_highlight(view)
      draw_source_highlight(view)
      draw_overlay(view)
    rescue StandardError
      nil
    ensure
      begin
        view.line_width = 1
      rescue StandardError
        nil
      end
    end

    def getExtents
      Sketchup.active_model.bounds
    end

    # ------------------------------------------------------------------
    private
    # ------------------------------------------------------------------

    # ---------- State helpers ----------

    def reset_state
      @state       = :pick_source
      @source_data = nil
    end

    def update_status
      if @state == :pick_source
        if @preselected.any?
          Sketchup.status_text =
            format('AdjustTextures: %<n>d face(s) pre-selected — Click SOURCE face to paste UV  |  Esc exit',
                   n: @preselected.length)
        else
          Sketchup.status_text =
            'AdjustTextures: Click SOURCE face to copy UV  |  Esc exit'
        end
      else
        Sketchup.status_text =
          'AdjustTextures: Click TARGET face to apply UV  |  Ctrl+click=new source  |  Shift+click=selection  |  Esc=reset'
      end
    end

    # ---------- Click handlers ----------

    def handle_pick_source(face, path, view)
      data = extract_uv_data(face, path)
      unless data
        UI.beep
        Sketchup.status_text = 'AdjustTextures: Source face has no texture — pick another face.'
        return
      end

      @source_data = data

      if @preselected.any?
        apply_to_preselected(view)
        @state = :pick_target
      else
        @state = :pick_target
      end

      update_status
      view.invalidate
    end

    def handle_pick_target(face, path, view)
      return if same_face?(@source_data[:face], face)

      model = view.model
      model.start_operation('Adjust Texture UV', true)
      begin
        apply_uv(@source_data, face, path)
        # Also apply to connected faces through hidden/smooth edges (curved surfaces)
        apply_to_connected_hidden_edges(face, path)
        model.commit_operation
      rescue StandardError => e
        model.abort_operation
        Yoo_Tools.log_debug("[AdjustTextureTool] #{e.class}: #{e.message}\n#{e.backtrace&.join("\n")}")
        UI.messagebox("AdjustTextures failed.\n\n#{e.class}: #{e.message}")
      end

      view.invalidate
    end

    def apply_to_preselected(view)
      return if @preselected.empty?

      model = Sketchup.active_model
      model.start_operation('Adjust Texture UV', true)
      begin
        @preselected.each do |rec|
          face = rec[:face]
          path = rec[:path]
          next unless face.valid?
          next if same_face?(@source_data[:face], face)

          apply_uv(@source_data, face, path)
        end
        model.commit_operation
      rescue StandardError => e
        model.abort_operation
        Yoo_Tools.log_debug("[AdjustTextureTool] preselect #{e.class}: #{e.message}\n#{e.backtrace&.join("\n")}")
        UI.messagebox("AdjustTextures (pre-select) failed.\n\n#{e.class}: #{e.message}")
      end

      view&.invalidate
    end

    # Apply UV to all currently selected faces (Shift+click)
    def apply_to_selection(view)
      model = view.model
      selected_faces = collect_preselected_faces(model.selection)
      return if selected_faces.empty?

      model.start_operation('Adjust Texture UV (Selection)', true)
      begin
        selected_faces.each do |rec|
          face = rec[:face]
          path = rec[:path]
          next unless face.valid?
          next if same_face?(@source_data[:face], face)

          apply_uv(@source_data, face, path)
        end
        model.commit_operation
      rescue StandardError => e
        model.abort_operation
        Yoo_Tools.log_debug("[AdjustTextureTool] selection #{e.class}: #{e.message}\n#{e.backtrace&.join("\n")}")
        UI.messagebox("AdjustTextures (selection) failed.\n\n#{e.class}: #{e.message}")
      end

      view.invalidate
    end

    # Apply UV to all faces connected by hidden/smooth edges (curved surfaces)
    def apply_to_connected_hidden_edges(start_face, start_path)
      return unless start_face.valid?

      # Build the starting transformation path
      start_tr = path_transformation(start_path)

      # Collect all connected faces through hidden/smooth edges using BFS
      to_process = [[start_face, start_path, start_tr]]
      processed = Set.new([start_face.entityID])
      connected_faces = []

      until to_process.empty?
        face, path, tr = to_process.shift
        connected_faces << [face, path]

        # Check all edges of this face
        face.edges.each do |edge|
          # Only follow hidden/smooth edges (soft or smooth)
          next unless edge.soft? || edge.smooth?

          # For each edge, check connected faces
          edge.faces.each do |connected_face|
            next if connected_face == face
            next if processed.include?(connected_face.entityID)

            # Determine if connected face is in same context or nested
            connected_path = determine_connected_path(connected_face, path, edge)
            connected_tr = path_transformation(connected_path)

            processed.add(connected_face.entityID)
            to_process << [connected_face, connected_path, connected_tr]
          end
        end
      end

      # Apply UV to all connected faces (skip the start face, already done)
      connected_faces[1..]&.each do |face, path|
        next unless face.valid?
        next if same_face?(@source_data[:face], face)

        apply_uv(@source_data, face, path)
      end
    rescue StandardError => e
      Yoo_Tools.log_debug("[AdjustTextureTool] connected #{e.class}: #{e.message}")
    end

    # Determine the instance path for a face connected via a shared edge
    def determine_connected_path(connected_face, base_path, shared_edge)
      # If connected face is in the same context, use same path
      return base_path if connected_face.parent == shared_edge.parent

      # If connected face is in a different context, we need to find the path
      # This handles cases where smooth edges connect across group/component boundaries
      if base_path.nil?
        # Face is in root context
        instance_path_for_entity(connected_face)
      else
        # Try to find if connected face is inside a nested instance
        containers = base_path.to_a
        test_path = Sketchup::InstancePath.new(containers)
        begin
          # Check if face is accessible through current path
          test_path.transformation
          base_path
        rescue StandardError
          # Face is in different context, compute fresh path
          instance_path_for_entity(connected_face)
        end
      end
    rescue StandardError
      base_path
    end

    # ---------- UV extraction ----------

    # Returns a Hash with everything needed to reproduce the UV mapping:
    #   :face, :path, :material, :u_world, :v_world, :anchor_world, :anchor_uv
    def extract_uv_data(face, path)
      mat = resolve_material(face, path)

      unless mat&.texture
        Sketchup.status_text = 'AdjustTextures: source face has no texture — pick another face.'
        return nil
      end

      # get_UVHelper(front, back) — no third argument; the 3rd param in the
      # API is a TextureWriter, not a Material, and is rarely needed.
      uvh = face.get_UVHelper(true, true)
      verts = face.vertices
      return nil if verts.length < 3

      tr = path_transformation(path)

      # Collect UV samples for ALL vertices, then pick the best non-collinear
      # triplet. Taking only the first 3 fails for rectangular faces where
      # verts 0-1-2 are collinear (consecutive corners of one edge).
      all_samples = []
      verts.each do |v|
        pt_local = v.position
        uv_pt    = uvh.get_front_UVQ(pt_local)
        next unless uv_pt

        w = uv_pt.z.abs < 1e-10 ? 1.0 : uv_pt.z
        all_samples << {
          pt_world: pt_local.transform(tr),
          u: uv_pt.x / w,
          v: uv_pt.y / w
        }
      end
      return nil if all_samples.length < 2

      samples = pick_noncollinear_samples(all_samples)
      u_world, v_world = uv_axes_from_samples(samples)
      return nil unless u_world && v_world

      anchor = samples[0]

      {
        face:          face,
        path:          path,
        material:      mat,
        u_world:       u_world,
        v_world:       v_world,
        anchor_world:  anchor[:pt_world],
        anchor_u:      anchor[:u],
        anchor_v:      anchor[:v]
      }
    end

    # Given ≥2 samples [{pt_world, u, v}], return [u_axis_world, v_axis_world]
    # where u_axis = (Δu/|Δu|² * 1.0) expressed as a world vector, etc.
    def uv_axes_from_samples(samples)
      # Use first two samples to build initial axes
      s0 = samples[0]
      s1 = samples[1]

      d_world = s1[:pt_world] - s0[:pt_world]
      du = s1[:u] - s0[:u]
      dv = s1[:v] - s0[:v]

      # d_world = du * U_axis + dv * V_axis
      # We need a second independent equation — use sample[2] if available,
      # otherwise synthesize a perpendicular.
      if samples.length >= 3
        s2     = samples[2]
        e_world = s2[:pt_world] - s0[:pt_world]
        eu = s2[:u] - s0[:u]
        ev = s2[:v] - s0[:v]

        u_axis = solve_uv_axis(d_world, e_world, du, eu)
        v_axis = solve_uv_axis(d_world, e_world, dv, ev)
      else
        # Fallback: single segment — assume axes are orthogonal
        len2 = d_world.dot(d_world)
        return nil if len2 < 1e-20

        if du.abs > 1e-10
          u_axis = Geom::Vector3d.new(d_world.x * du / len2,
                                      d_world.y * du / len2,
                                      d_world.z * du / len2)
        else
          u_axis = Geom::Vector3d.new(0, 0, 0)
        end

        if dv.abs > 1e-10
          v_axis = Geom::Vector3d.new(d_world.x * dv / len2,
                                      d_world.y * dv / len2,
                                      d_world.z * dv / len2)
        else
          v_axis = Geom::Vector3d.new(0, 0, 0)
        end
      end

      [u_axis, v_axis]
    rescue StandardError
      [nil, nil]
    end

    # Solve: given two world-displacement vectors d, e and two scalars a, b,
    # find axis A such that d·A = a and e·A = b (least-squares via 3-unknown
    # overdetermined system solved with pseudo-inverse of [d; e]).
    def solve_uv_axis(d, e, a, b)
      # Build 2×3 system [d; e] * A = [a; b], solve via normal equations.
      # Normal eqs: [d·d  d·e; d·e  e·e] * [λ1; λ2] = [a; b]
      # A = λ1*d + λ2*e
      dd = d.dot(d)
      ee = e.dot(e)
      de = d.dot(e)
      det = dd * ee - de * de
      # Use a relative threshold — det can be small for small faces in inches.
      # Reject only if det is tiny relative to the magnitudes involved.
      return nil if det.abs < 1e-10 * (dd * ee + 1e-30)

      lam1 = (a * ee - b * de) / det
      lam2 = (b * dd - a * de) / det

      Geom::Vector3d.new(
        lam1 * d.x + lam2 * e.x,
        lam1 * d.y + lam2 * e.y,
        lam1 * d.z + lam2 * e.z
      )
    rescue StandardError
      nil
    end

    # ---------- UV application ----------

    def apply_uv(src, target_face, target_path)
      mat = src[:material]
      return unless mat&.texture

      # If the target face lives in a component definition shared by multiple
      # instances, per-face UV would change ALL instances at once (and SketchUp
      # often won't redraw the clicked one). Make this instance unique first so
      # the UV edit affects only the face the user clicked.
      target_face = ensure_unique_target(target_face, target_path)
      return unless target_face&.valid?

      target_tr = path_transformation(target_path)

      u_world = src[:u_world]
      v_world = src[:v_world]

      # Guard: if UV axes are zero-length (degenerate solve on source face),
      # there is nothing valid to apply.
      return if u_world.nil? || v_world.nil? || u_world.length < 1e-12 || v_world.length < 1e-12

      anchor_world = src[:anchor_world]
      anchor_u     = src[:anchor_u]
      anchor_v     = src[:anchor_v]

      verts_3 = pick_three_noncollinear(target_face.vertices)

      # Direct mapping: each LOCAL vertex corresponds to exactly one WORLD point.
      # Compute its UV straight from the world point using the source's world-space
      # UV gradient vectors. This reproduces the source mapping exactly — including
      # diagonal orientation — for parallel/coplanar faces, with no axis snapping.
      mapping = build_world_mapping(verts_3, target_tr, anchor_world, anchor_u, anchor_v, u_world, v_world)

      # For faces (nearly) perpendicular to the source UV plane, all target points
      # collapse to ~the same value along one axis → degenerate UV triangle, which
      # position_material rejects. Fall back to axes projected into the target plane.
      if uv_triangle_degenerate?(mapping)
        target_normal_world = transform_normal_vec(target_face.normal, target_tr)
        target_normal_world.normalize!
        u_proj, v_proj = plane_projected_axes(u_world, v_world, target_normal_world)
        mapping = build_world_mapping(verts_3, target_tr, anchor_world, anchor_u, anchor_v, u_proj, v_proj)
      end

      front_visible = face_front_visible?(target_face, target_tr)
      target_face.position_material(mat, mapping, front_visible)
    rescue StandardError => e
      Yoo_Tools.log_debug("[AdjustTextureTool#apply_uv] #{e.class}: #{e.message}\n#{e.backtrace&.first(3)&.join("\n")}")
      raise
    end

    # Build a position_material mapping array [pt_local, uv, ...] for the given
    # vertices, computing each UV from the vertex's WORLD position via the
    # source's world-space UV gradient vectors.
    def build_world_mapping(verts, target_tr, anchor_world, anchor_u, anchor_v, u_axis, v_axis)
      mapping = []
      verts.each do |vtx|
        pt_local = vtx.position
        pt_world = pt_local.transform(target_tr)
        delta    = pt_world - anchor_world
        u_val    = anchor_u + delta.dot(u_axis)
        v_val    = anchor_v + delta.dot(v_axis)
        mapping << pt_local << Geom::Point3d.new(u_val, v_val, 0)
      end
      mapping
    end

    # True if the 3 UV points in a mapping array are (nearly) collinear, which
    # makes position_material reject the mapping.
    def uv_triangle_degenerate?(mapping)
      uv0 = mapping[1]
      uv1 = mapping[3]
      uv2 = mapping[5]
      return true unless uv0 && uv1 && uv2

      d1 = Geom::Vector3d.new(uv1.x - uv0.x, uv1.y - uv0.y, 0)
      d2 = Geom::Vector3d.new(uv2.x - uv0.x, uv2.y - uv0.y, 0)
      area = (d1.x * d2.y - d1.y * d2.x).abs
      area < 1e-6
    end

    # Project source UV axes into the target plane and guarantee both are
    # non-zero and span the plane (used when the direct mapping is degenerate).
    def plane_projected_axes(u_world, v_world, normal)
      src_u_len = u_world.length
      src_v_len = v_world.length
      src_u_len = 1.0 if src_u_len < 1e-12
      src_v_len = 1.0 if src_v_len < 1e-12

      u_proj, v_proj = project_uv_axes_to_plane(u_world, v_world, normal)

      if u_proj.nil? || u_proj.length < 1e-12
        base = v_proj && v_proj.length > 1e-12 ? v_proj : in_plane_fallback(normal, src_u_len)
        u_proj = normal * base
        u_proj.length = src_u_len if u_proj.length > 1e-12
      end
      if v_proj.nil? || v_proj.length < 1e-12
        base = u_proj && u_proj.length > 1e-12 ? u_proj : in_plane_fallback(normal, src_v_len)
        v_proj = base * normal
        v_proj.length = src_v_len if v_proj.length > 1e-12
      end
      [u_proj, v_proj]
    end

    # Determine whether the face's front side faces the camera, so we set the
    # material on the visible side.
    def face_front_visible?(target_face, target_tr)
      normal_world = transform_normal_vec(target_face.normal, target_tr)
      normal_world.normalize!
      camera_pos    = Sketchup.active_model.active_view.camera.eye
      face_pt_world = target_face.vertices[0].position.transform(target_tr)
      (camera_pos - face_pt_world).dot(normal_world) > 0
    rescue StandardError
      true
    end

    # If the target face's containing instance shares its definition with other
    # instances, editing per-face UV would affect them all. Make the leaf
    # instance unique, then return the corresponding face in the new definition.
    # If the definition is already unique (or face is not nested) returns the
    # original face unchanged.
    def ensure_unique_target(target_face, target_path)
      return target_face if target_path.nil?

      containers = target_path.to_a
      leaf = containers.last
      unless leaf.is_a?(Sketchup::ComponentInstance) || leaf.is_a?(Sketchup::Group)
        return target_face
      end

      defn = leaf.respond_to?(:definition) ? leaf.definition : nil
      count = defn ? defn.count_used_instances : 1
      Yoo_Tools.log_debug("[ensure_unique_target] leaf=#{leaf.class} count_used=#{count}")
      return target_face if count <= 1

      # Record old face's local vertex positions so we can re-find it after the
      # definition is copied (make_unique invalidates the old face reference).
      old_positions = target_face.vertices.map { |v| v.position.to_a }

      leaf.make_unique
      new_defn = leaf.definition
      new_face = find_matching_face(new_defn.entities, old_positions)
      Yoo_Tools.log_debug("[ensure_unique_target] made unique; new_face valid=#{new_face&.valid?}")
      new_face || target_face
    rescue StandardError => e
      Yoo_Tools.log_debug("[ensure_unique_target] #{e.class}: #{e.message}")
      target_face
    end

    # Find the face in `entities` whose local vertex positions match `target_positions`.
    def find_matching_face(entities, target_positions)
      target_key = target_positions.map { |p| p.map { |c| c.round(3) } }.sort
      entities.grep(Sketchup::Face).find do |f|
        key = f.vertices.map { |v| v.position.to_a.map { |c| c.round(3) } }.sort
        key == target_key
      end
    end

    # From a list of UV samples [{pt_world, u, v}], return the best triplet
    # whose world-space positions form a non-degenerate triangle.
    # This ensures solve_uv_axis gets linearly-independent displacement vectors.
    def pick_noncollinear_samples(samples)
      return samples if samples.length <= 2

      s0 = samples[0]
      p0 = s0[:pt_world]

      # Find s1: furthest from s0 for numerical stability
      s1 = samples[1..].max_by { |s| s[:pt_world].distance(p0) } || samples[1]
      p1 = s1[:pt_world]
      d01 = p1 - p0
      len01 = d01.length
      return [s0, s1] if len01 < 1e-6

      # Find s2: maximises the cross-product magnitude (= triangle area * 2)
      best_s2 = nil
      best_area = 0
      samples.each do |s|
        next if s.equal?(s0) || s.equal?(s1)
        cross = d01.cross(s[:pt_world] - p0)
        area = cross.length
        if area > best_area
          best_area = area
          best_s2 = s
        end
      end

      best_s2 ? [s0, s1, best_s2] : [s0, s1]
    rescue StandardError
      samples.first(3)
    end

    # Return 3 non-collinear vertices from the list (guaranteed for any valid face).
    def pick_three_noncollinear(vertices)
      return vertices.first(3) if vertices.length <= 3

      v0 = vertices[0]
      p0 = v0.position
      # Find v1: first vertex not coincident with v0
      v1 = vertices[1..]&.find { |v| v.position.distance(p0) > 1e-6 } || vertices[1]
      p1 = v1.position
      d01 = p1 - p0
      # Find v2: first vertex not collinear with v0-v1
      v2 = vertices.find do |v|
        next false if v.entityID == v0.entityID || v.entityID == v1.entityID
        d = v.position - p0
        d01.cross(d).length > 1e-6
      end
      v2 ||= vertices.find { |v| v.entityID != v0.entityID && v.entityID != v1.entityID } || vertices[2]
      [v0, v1, v2]
    rescue StandardError
      vertices.first(3)
    end

    # Return an arbitrary in-plane vector of given length when a UV axis collapses.
    def in_plane_fallback(normal, length)
      arb = normal.parallel?(Geom::Vector3d.new(1, 0, 0)) ? Geom::Vector3d.new(0, 1, 0) : Geom::Vector3d.new(1, 0, 0)
      v = normal * arb
      v.length = length
      v
    rescue StandardError
      Geom::Vector3d.new(length, 0, 0)
    end

    # Project source UV axes onto the target face plane.
    # The component of each axis along the face normal is removed.
    def project_uv_axes_to_plane(u_world, v_world, face_normal)
      u_proj = u_world - face_normal * u_world.dot(face_normal)
      v_proj = v_world - face_normal * v_world.dot(face_normal)

      [
        u_proj.length > 1e-12 ? u_proj : nil,
        v_proj.length > 1e-12 ? v_proj : nil
      ]
    rescue StandardError
      [nil, nil]
    end

    # Project a point onto a plane (plane defined by [point_on_plane, normal])
    def project_point_to_plane(pt, plane)
      n   = plane[1]
      p0  = plane[0]
      dist = (pt - p0).dot(n)
      Geom::Point3d.new(pt.x - n.x * dist,
                        pt.y - n.y * dist,
                        pt.z - n.z * dist)
    rescue StandardError
      pt
    end

    # ---------- Pre-selection helpers ----------

    def collect_preselected_faces(selection)
      list = []
      seen = {}
      selection.each do |ent|
        collect_faces_from_entity(ent, nil, list, seen, true)
      end
      list
    end

    # Recursively collect faces from a selected entity. Selecting a group or
    # component yields all faces inside it (and nested instances), each tagged
    # with the instance path needed to compute its world transform.
    #   container_chain : array of container instances leading to `ent` (or nil)
    #   top_level       : true when `ent` came directly from the model selection
    def collect_faces_from_entity(ent, container_chain, list, seen, top_level)
      return unless ent&.valid?

      if ent.is_a?(Sketchup::Face)
        return if seen[ent.entityID]

        seen[ent.entityID] = true
        path =
          if container_chain && !container_chain.empty?
            safe_instance_path(container_chain)
          elsif top_level
            instance_path_for_entity(ent)
          end
        list << { face: ent, path: path }
      elsif ent.is_a?(Sketchup::Group) || ent.is_a?(Sketchup::ComponentInstance)
        defn = ent.respond_to?(:definition) ? ent.definition : nil
        return unless defn

        base = container_chain
        if base.nil?
          ancestors = top_level ? (instance_path_for_entity(ent)&.to_a || []) : []
          base = ancestors
        end
        new_chain = base + [ent]
        defn.entities.each do |child|
          collect_faces_from_entity(child, new_chain, list, seen, false)
        end
      end
    rescue StandardError => e
      Yoo_Tools.log_debug("[collect_faces_from_entity] #{e.class}: #{e.message}")
    end

    # ---------- Pick helpers ----------

    # Pick the frontmost VISIBLE face at screen position (x,y), regardless of
    # nesting depth. Uses View#pick_helper, which picks against the rendered
    # image — so it honours hidden geometry, hidden layers/tags and active
    # section cuts (unlike Model#raytest, which intersects raw geometry and can
    # return faces the user cannot actually see).
    # Returns [face, instance_path_or_nil].
    def pick_face_and_path(view, x, y)
      ph = view.pick_helper
      ph.do_pick(x, y)

      ph.count.times do |i|
        leaf = ph.leaf_at(i)
        next unless leaf.is_a?(Sketchup::Face) && leaf.valid?

        path_array = ph.path_at(i) || []
        containers = path_array[0...-1].select { |e|
          e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
        }
        instance_path = containers.empty? ? nil : safe_instance_path(containers)
        return [leaf, instance_path]
      end

      [nil, nil]
    rescue StandardError
      [nil, nil]
    end

    def safe_instance_path(containers)
      Sketchup::InstancePath.new(containers)
    rescue StandardError
      nil
    end

    def path_transformation(path)
      return Geom::Transformation.new unless path.respond_to?(:transformation)

      path.transformation
    rescue StandardError
      Geom::Transformation.new
    end

    def instance_path_for_entity(entity)
      instances = []
      container = entity.parent
      loop do
        owner = container.parent
        break if owner.is_a?(Sketchup::Model)

        instances.unshift(owner) if owner.is_a?(Sketchup::Group) || owner.is_a?(Sketchup::ComponentInstance)
        container = owner.parent
      end
      return nil if instances.empty?

      Sketchup::InstancePath.new(instances)
    rescue StandardError
      nil
    end

    def same_face?(face_a, face_b)
      face_a&.valid? && face_b&.valid? && face_a.entityID == face_b.entityID
    end

    # ---------- Drawing ----------

    def draw_hover_highlight(view)
      face = @hover_face
      return unless face&.valid?
      return if @state == :pick_target && same_face?(@source_data&.fetch(:face, nil), face)

      color_fill    = Sketchup::Color.new(102, 204, 255, 60)
      color_outline = Sketchup::Color.new(0, 153, 255, 255)
      draw_face_tris(view, face, @hover_path, color_fill)
      draw_face_outline(view, face, @hover_path, color_outline, 2)
    rescue StandardError
      nil
    end

    def draw_source_highlight(view)
      return unless @state == :pick_target && @source_data

      face = @source_data[:face]
      return unless face&.valid?

      color_fill    = Sketchup::Color.new(255, 153, 0, 70)
      color_outline = Sketchup::Color.new(255, 153, 0, 255)
      draw_face_tris(view, face, @source_data[:path], color_fill)
      draw_face_outline(view, face, @source_data[:path], color_outline, 3)
    rescue StandardError
      nil
    end

    def draw_face_tris(view, face, path, color)
      tr   = path_transformation(path)
      mesh = face.mesh(7)
      pts  = mesh.points
      tris = []
      mesh.polygons.each do |poly|
        idx = poly.map { |i| i.abs - 1 }
        next if idx.length < 3

        p0 = pts[idx[0]].transform(tr)
        (1...(idx.length - 1)).each do |i|
          tris << p0 << pts[idx[i]].transform(tr) << pts[idx[i + 1]].transform(tr)
        end
      end
      unless tris.empty?
        view.drawing_color = color
        view.draw(GL_TRIANGLES, tris)
      end
    rescue StandardError
      nil
    end

    def draw_face_outline(view, face, path, color, width)
      tr    = path_transformation(path)
      outer = face.outer_loop
      return unless outer

      pts = outer.vertices.map { |v| v.position.transform(tr) }
      return if pts.length < 3

      view.line_width      = width
      view.drawing_color   = color
      view.draw(GL_LINE_LOOP, pts)
    rescue StandardError
      nil
    end

    def draw_overlay(view)
      lines = overlay_lines
      return if lines.empty?

      ui  = ui_scale
      pos = [@mouse_x + (OVERLAY_OFFSET_X * ui), @mouse_y + (OVERLAY_OFFSET_Y * ui)]
      ops = { color: Sketchup::Color.new(255, 255, 255), size: (FONT_SIZE * ui).round }

      line_h  = ((FONT_SIZE + 4) * ui).round
      max_w   = lines.map { |l| text_width_px(view, l) }.max || 0
      pad_x   = (OVERLAY_PADDING_X * ui).round
      pad_y   = (OVERLAY_PADDING_Y * ui).round

      bg_l = pos[0] - pad_x
      bg_t = pos[1] - pad_y
      bg_r = pos[0] + max_w + pad_x
      bg_b = pos[1] + (line_h * lines.length) + pad_y

      lift   = (bg_b - bg_t) + (8 * ui).round
      bg_t  -= lift
      bg_b  -= lift
      pos[1] -= lift

      bg   = Sketchup::Color.new(0, 0, 0, 150)
      bd   = Sketchup::Color.new(255, 255, 255, 90)
      pts2d = [[bg_l, bg_t], [bg_r, bg_t], [bg_r, bg_b], [bg_l, bg_b]]

      view.drawing_color = bg
      begin
        view.draw2d(GL_QUADS, pts2d)
      rescue StandardError
        view.draw2d(GL_TRIANGLE_FAN, pts2d)
      end
      view.line_width    = 1
      view.drawing_color = bd
      view.draw2d(GL_LINE_LOOP, pts2d)

      lines.each_with_index do |line, i|
        view.draw_text([pos[0], pos[1] + (i * line_h)], line, ops)
      end
    rescue StandardError
      nil
    end

    def overlay_lines
      face = @hover_face
      mat_name =
        if face&.valid? && face.material&.texture
          face.material.name
        elsif face&.valid? && face.material
          face.material.name
        else
          nil
        end

      case @state
      when :pick_source
        lines = ['Click SOURCE face to copy UV']
        lines << "Hover: #{mat_name}" if mat_name
        lines
      when :pick_target
        src_name = @source_data[:material]&.name
        lines = ["Source: #{src_name || '(unnamed)'}  — Click TARGET face(s)"]
        lines << "Hover: #{mat_name}" if mat_name
        lines
      else
        []
      end
    end

    # ---------- Material helpers ----------

    # Return the effective material with a texture for a face.
    # SketchUp allows material to be on the face itself OR on any ancestor
    # container (group/component). Walk up the instance path to find it.
    def resolve_material(face, path)
      # 1. Face front material
      mat = face.material
      return mat if mat&.texture

      # 2. Walk containers innermost → outermost
      containers = path_to_containers(path)
      containers.reverse_each do |container|
        mat = container.material
        return mat if mat&.texture
      end

      # 3. Face back material
      mat = face.back_material
      return mat if mat&.texture

      # 4. Return nil
      nil
    rescue StandardError
      nil
    end

    # Extract the array of Group/ComponentInstance containers from an InstancePath.
    def path_to_containers(path)
      return [] unless path

      if path.respond_to?(:to_a)
        path.to_a.select { |e| e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance) }
      else
        []
      end
    rescue StandardError
      []
    end

    # ---------- Geometry helpers ----------

    # Transform a normal vector correctly under an affine transformation.
    # Must use (M^-1)^T (inverse-transpose of the linear part), NOT the full transform,
    # to handle non-uniform scaling inside groups.
    def transform_normal_vec(normal, transformation)
      t = transformation
      # Extract linear 3×3 columns from the Transformation
      xi = t.xaxis
      yi = t.yaxis
      zi = t.zaxis
      # Build 3×3 matrix M = [xi, yi, zi] as columns
      m = [[xi.x, yi.x, zi.x],
           [xi.y, yi.y, zi.y],
           [xi.z, yi.z, zi.z]]
      det =
        m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) -
        m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) +
        m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
      if det.abs < 1e-12
        # Degenerate — fall back to naive transform of the unit normal
        n = normal.clone
        n.transform!(transformation)
        n.normalize!
        return n
      end
      inv_det = 1.0 / det
      # Cofactor matrix (= det * M^-T) — each entry divided by det gives (M^-1)^T
      c00 = (m[1][1] * m[2][2] - m[1][2] * m[2][1]) * inv_det
      c10 = -(m[0][1] * m[2][2] - m[0][2] * m[2][1]) * inv_det
      c20 = (m[0][1] * m[1][2] - m[0][2] * m[1][1]) * inv_det
      c01 = -(m[1][0] * m[2][2] - m[1][2] * m[2][0]) * inv_det
      c11 = (m[0][0] * m[2][2] - m[0][2] * m[2][0]) * inv_det
      c21 = -(m[0][0] * m[1][2] - m[0][2] * m[1][0]) * inv_det
      c02 = (m[1][0] * m[2][1] - m[1][1] * m[2][0]) * inv_det
      c12 = -(m[0][0] * m[2][1] - m[0][1] * m[2][0]) * inv_det
      c22 = (m[0][0] * m[1][1] - m[0][1] * m[1][0]) * inv_det
      nx = c00 * normal.x + c01 * normal.y + c02 * normal.z
      ny = c10 * normal.x + c11 * normal.y + c12 * normal.z
      nz = c20 * normal.x + c21 * normal.y + c22 * normal.z
      n = Geom::Vector3d.new(nx, ny, nz)
      n.normalize!
      n
    rescue StandardError
      n = normal.clone
      n.normalize!
      n
    end

    # ---------- Cursor ----------

    def cursor_id
      return @@cursor_texture_id if @@cursor_texture_id

      path = File.join(__dir__, 'UI', 'cursor_texture.svg')
      @@cursor_texture_id =
        if File.exist?(path)
          UI.create_cursor(path, 3, 3)
        else
          CURSOR_PENCIL
        end
    rescue StandardError
      @@cursor_texture_id = CURSOR_PENCIL
    end

    # ---------- Utilities ----------

    def ui_scale
      UI.respond_to?(:scale_factor) ? UI.scale_factor.to_f : 1.0
    end

    def text_width_px(view, text)
      if view.respond_to?(:text_width)
        view.text_width(text)
      else
        (text.length * scaled_font_size * 0.6).ceil
      end
    end

    def scaled_font_size
      if UI.respond_to?(:scale_factor)
        (FONT_SIZE * UI.scale_factor).round
      else
        FONT_SIZE
      end
    end
  end
  # rubocop:enable Metrics/ClassLength, Metrics/MethodLength, Metrics/AbcSize,
  #   Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity,
  #   Naming/MethodName, Naming/MethodParameterName,
  #   SketchupSuggestions/Compatibility
end
