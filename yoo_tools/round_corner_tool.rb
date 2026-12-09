# frozen_string_literal: true

module Yoo_Tools
  # Round Corner Tool: rounds or bevels selected edges between two adjacent faces.
  #
  # Improvement over Fredo6 RoundCorner: per-edge auto-cap of the offset based on the
  # adjacent face geometry, so tight corners cannot generate self-intersecting or
  # overlapping faces. Edges that would overlap their neighbours are clamped to a
  # safe maximum (or flagged red in strict mode); the preview color codes each edge.
  #
  # Sketchup::Tool uses CamelCase callbacks; geometry + UI are intentionally grouped.
  # rubocop:disable Metrics/ClassLength, Metrics/MethodLength, Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Naming/MethodName, Naming/MethodParameterName, Naming/VariableName, SketchupSuggestions/Compatibility
  class RoundCornerTool
    DEFAULT_OFFSET_INCHES = 0.5
    DEFAULT_SEGMENTS = 8
    MAX_SEGMENTS = 60
    MIN_SEGMENTS = 1
    MIN_OFFSET = 1.0e-6
    SAFE_MARGIN_FRACTION = 0.985
    PLANAR_DOT_TOL = 0.999
    MIN_DIHEDRAL_RADIANS = 1.0e-3
    POSITION_TOL = 1.0e-6
    # Edges meeting ~90° at a box corner: treat as triple-corner (vertex blend).
    ORTHOGONAL_EDGE_DOT_MAX = 0.22
    # Match caps skipped at the same geometric point (after fillets, positions may differ slightly).
    SKIP_CAP_POINT_DISTANCE = 0.003

    OVERLAY_OFFSET_X = 14
    OVERLAY_OFFSET_Y = 14
    OVERLAY_PADDING_X = 10
    OVERLAY_PADDING_Y = 6
    FONT_SIZE = 11
    CURSOR_DEFAULT = 632
    TAB_KEY = 9 # VK_TAB

    MODES = %i[round bevel].freeze
    MODE_LABELS = { round: 'Round', bevel: 'Bevel' }.freeze

    def initialize
      @offset = DEFAULT_OFFSET_INCHES
      @segments = DEFAULT_SEGMENTS
      @mode = :round
      @auto_cap = true
      @soft_smooth = true
      @mouse_x = 0
      @mouse_y = 0
      @plans = []
      @errors = []
      @copy_modifier_physical_down = false
    end

    def activate
      gather_and_compute
      update_status
      Sketchup.active_model.active_view.invalidate
    end

    def deactivate(view)
      @copy_modifier_physical_down = false
      Sketchup.status_text = ''
      Sketchup.vcb_label = ''
      Sketchup.vcb_value = ''
      return unless view

      view.invalidate
    end

    def suspend(view)
      @copy_modifier_physical_down = false
      return unless view

      view.invalidate
    end

    def resume(view)
      gather_and_compute
      update_status
      view&.invalidate
    end

    def onCancel(_reason, view)
      view.model.select_tool(nil)
    end

    def onMouseMove(_flags, x, y, view)
      @mouse_x = x
      @mouse_y = y
      view.invalidate
    end

    def onLButtonUp(_flags, _x, _y, view)
      apply!(view)
    end

    def onSetCursor
      UI.set_cursor(CURSOR_DEFAULT)
    rescue StandardError
      nil
    end

    def enableVCB?
      true
    end

    def onUserText(text, view)
      raw = text.to_s.strip.downcase
      return if raw.empty?

      if raw.end_with?('s') && !raw.end_with?('ss')
        digits = raw.delete_suffix('s').strip
        n = Integer(digits, exception: false)
        if n && n >= MIN_SEGMENTS && n <= MAX_SEGMENTS
          @segments = n
        else
          UI.beep
          Sketchup.status_text = "Round Corner: segments must be #{MIN_SEGMENTS}..#{MAX_SEGMENTS}"
          return
        end
      else
        len = parse_length(raw)
        if len && len > MIN_OFFSET
          @offset = len
        else
          UI.beep
          Sketchup.status_text = "Round Corner: invalid offset '#{text}'."
          return
        end
      end
      gather_and_compute
      update_status
      view.invalidate
    end

    def onKeyDown(key, _repeat, flags, view)
      track_copy_modifier_physical(key, true)

      changed = true
      case key
      when 13, 10 # Enter
        apply!(view)
        return true
      when TAB_KEY
        if sketchup_copy_modifier_active?(flags) || @copy_modifier_physical_down
          @soft_smooth = !@soft_smooth
        else
          @mode = (@mode == :round ? :bevel : :round)
        end
      when 117 # F6 — toggle auto-cap (kept off single-letter shortcuts)
        @auto_cap = !@auto_cap
      else
        changed = false
      end
      if changed
        gather_and_compute
        update_status
        view.invalidate
      end
      changed
    end

    def onKeyUp(key, _repeat, _flags, view)
      track_copy_modifier_physical(key, false)
      view&.invalidate
    end

    def draw(view)
      draw_edges(view)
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

    private

    def sketchup_copy_modifier_active?(flags)
      flags.anybits?(COPY_MODIFIER_MASK)
    rescue StandardError
      false
    end

    def track_copy_modifier_physical(key, down)
      case key
      when VK_CONTROL, VK_ALT
        @copy_modifier_physical_down = down
      end
    end

    # ----- Plan computation -----

    def gather_and_compute
      model = Sketchup.active_model
      edges = model.selection.grep(Sketchup::Edge).select(&:valid?)
      @plans = []
      @errors = []

      edges.each do |edge|
        plan = build_plan(edge)
        if plan.is_a?(Hash)
          @plans << plan
        else
          @errors << { edge: edge, reason: plan.to_s }
        end
      end

      mark_shared_endpoints
    end

    def mark_shared_endpoints
      vertex_count = Hash.new(0)
      @plans.each do |p|
        vertex_count[p[:edge].start.entityID] += 1
        vertex_count[p[:edge].end.entityID] += 1
      end
      # Two passes: first counts (above), second tags (below). Cannot combine
      # because tagging needs the full count first.
      @plans.each do |p| # rubocop:disable Style/CombinableLoops
        p[:vA_shared] = vertex_count[p[:edge].start.entityID] > 1
        p[:vB_shared] = vertex_count[p[:edge].end.entityID] > 1
      end
    end

    # After partial fillets, an edge may border 3+ faces. Use the two whose normals
    # differ most (main dihedral), not a sliver between two coplanar regions.
    def two_faces_for_rounding(faces)
      faces = faces.select(&:valid?)
      return nil if faces.length < 2
      return [faces[0], faces[1]] if faces.length == 2

      best_pair = nil
      best_angle = -1.0
      faces.combination(2) do |fa, fb|
        ang = fa.normal.angle_between(fb.normal)
        if ang > best_angle
          best_angle = ang
          best_pair = [fa, fb]
        end
      end
      best_pair
    end

    def build_plan(edge)
      return 'invalid edge' unless edge.valid?

      incident = edge.faces.select(&:valid?)
      pair = two_faces_for_rounding(incident)
      return "edge has #{incident.length} face(s) (need 2+ for rounding)" unless pair

      f1, f2 = pair
      vA = edge.start
      vB = edge.end
      posA = vA.position
      posB = vB.position
      dir = posB - posA
      return 'edge too short' if dir.length < MIN_OFFSET

      dir.normalize!

      b1 = in_face_perp(f1, edge, dir)
      b2 = in_face_perp(f2, edge, dir)
      return 'cannot compute face directions' unless b1 && b2

      cos_alpha = clamp(b1.dot(b2), -1.0, 1.0)
      alpha = Math.acos(cos_alpha)
      return 'faces nearly coplanar' if alpha < MIN_DIHEDRAL_RADIANS

      half_alpha = alpha / 2.0
      bis = b1 + b2
      return 'faces nearly back-to-back' if bis.length < 1.0e-9

      bis.normalize!

      safe = compute_max_safe_offset(edge, f1, f2)
      requested = @offset
      effective = if @auto_cap && requested > safe
                    [safe * SAFE_MARGIN_FRACTION, MIN_OFFSET].max
                  else
                    requested
                  end
      capped = effective < requested - 1.0e-9

      {
        edge: edge,
        f1: f1,
        f2: f2,
        vA: vA,
        vB: vB,
        posA: posA,
        posB: posB,
        dir: dir,
        b1: b1,
        b2: b2,
        alpha: alpha,
        half_alpha: half_alpha,
        bis: bis,
        safe_offset: safe,
        offset: effective,
        capped: capped,
        unsafe: !@auto_cap && requested > safe,
        ents: resolve_entities_owner(edge)
      }
    end

    # In-face perpendicular: unit vector perpendicular to edge, lying in face's plane,
    # pointing INTO the face's interior from the edge.
    def in_face_perp(face, edge, dir)
      n = face.normal.clone
      n.normalize!
      b = n * dir
      return nil if b.length < 1.0e-9

      b.normalize!

      e_mid = midpoint(edge.start.position, edge.end.position)
      f_mid = face_centroid(face)
      to_center = f_mid - e_mid
      along = to_center.dot(dir)
      proj = Geom::Vector3d.new(
        to_center.x - (dir.x * along),
        to_center.y - (dir.y * along),
        to_center.z - (dir.z * along)
      )
      b.reverse! if b.dot(proj).negative?
      b
    end

    def midpoint(p1, p2)
      Geom::Point3d.new((p1.x + p2.x) * 0.5, (p1.y + p2.y) * 0.5, (p1.z + p2.z) * 0.5)
    end

    def face_centroid(face)
      cx = 0.0
      cy = 0.0
      cz = 0.0
      vs = face.outer_loop.vertices
      n = vs.length.to_f
      return Geom::Point3d.new(0, 0, 0) if n < 1

      vs.each do |v|
        p = v.position
        cx += p.x
        cy += p.y
        cz += p.z
      end
      Geom::Point3d.new(cx / n, cy / n, cz / n)
    end

    def compute_max_safe_offset(edge, f1, f2)
      mins = []
      [[edge.start, f1], [edge.end, f1], [edge.start, f2], [edge.end, f2]].each do |v, f|
        d = max_offset_at_corner(edge, v, f)
        mins << d if d&.positive?
      end
      mins.empty? ? Float::INFINITY : mins.min
    end

    # Maximum offset perpendicular to edge in face f at vertex v, before the
    # offset line crosses the neighbor edge (other f-edge sharing v).
    def max_offset_at_corner(edge, vertex, face)
      neighbor = neighbor_face_edge(edge, vertex, face)
      return nil unless neighbor

      e_dir_pt = other_vertex_of_edge(edge, vertex).position - vertex.position
      g_dir_pt = other_vertex_of_edge(neighbor, vertex).position - vertex.position
      glen = g_dir_pt.length
      ed = e_dir_pt.length
      return nil if glen < 1.0e-9 || ed < 1.0e-9

      g_dir_pt.normalize!
      e_dir_pt.normalize!
      cos_t = clamp(e_dir_pt.dot(g_dir_pt), -1.0, 1.0)
      sin_t = Math.sqrt(1.0 - (cos_t * cos_t))
      return nil if sin_t < 1.0e-9

      glen * sin_t
    end

    def neighbor_face_edge(edge, vertex, face)
      face.edges.find { |e| e != edge && (e.start == vertex || e.end == vertex) }
    end

    def other_vertex_of_edge(edge, vertex)
      edge.start == vertex ? edge.end : edge.start
    end

    def resolve_entities_owner(entity)
      return entity if entity.is_a?(Sketchup::Entities)

      if entity.respond_to?(:parent)
        parent = entity.parent
        return parent if parent.is_a?(Sketchup::Entities)
        return parent.active_entities if parent.is_a?(Sketchup::Model)
      end
      Sketchup.active_model.active_entities
    rescue StandardError
      Sketchup.active_model.active_entities
    end

    # ----- Arc point generation -----

    def compute_arc_points(plan, vertex_pos)
      offset = plan[:offset]
      half_alpha = plan[:half_alpha]
      bis = plan[:bis]
      b1 = plan[:b1]
      b2 = plan[:b2]
      dir = plan[:dir]

      p_start = vertex_pos.offset(scale_vector(b1, offset))
      p_end = vertex_pos.offset(scale_vector(b2, offset))

      if @mode == :bevel
        [p_start, p_end]
      else
        n = @segments
        if n <= 1
          [p_start, p_end]
        else
          center_dist = offset / Math.sin(half_alpha)
          center = vertex_pos.offset(scale_vector(bis, center_dist))
          r1 = p_start - center
          r2 = p_end - center
          cross = r1 * r2
          sign = cross.dot(dir) >= 0 ? 1.0 : -1.0
          total = plan[:alpha]

          pts = [p_start]
          (1..(n - 1)).each do |i|
            t = i.to_f / n
            tr = Geom::Transformation.rotation(center, dir, sign * total * t)
            pts << p_start.transform(tr)
          end
          pts << p_end
          pts
        end
      end
    end

    def scale_vector(v, s)
      Geom::Vector3d.new(v.x * s, v.y * s, v.z * s)
    end

    def clamp(v, lo, hi)
      return lo if v < lo
      return hi if v > hi

      v
    end

    def dedupe_edges(edges)
      seen = {}
      edges.each_with_object([]) do |e, acc|
        next unless e&.valid?

        id = e.entityID
        next if seen[id]

        seen[id] = true
        acc << e
      end
    end

    def edge_plan_pairs(pending)
      pairs = []
      pending.each do |edge|
        next unless edge.valid?

        plan = build_plan(edge)
        pairs << [edge, plan] if plan.is_a?(Hash)
      end
      pairs
    end

    def vertex_degree_in_pending(vertex, pending)
      return 0 unless vertex&.valid?

      pending.count { |e| e.valid? && (e.start == vertex || e.end == vertex) }
    end

    # Prefer "leaf" edges in the selection subgraph (min endpoint degree), then longer edges.
    def pick_next_edge_plan(pairs, pending)
      pairs.min_by do |edge, plan|
        d_a = vertex_degree_in_pending(plan[:vA], pending)
        d_b = vertex_degree_in_pending(plan[:vB], pending)
        min_d = [d_a, d_b].min
        max_d = [d_a, d_b].max
        len = edge.length.to_f
        [min_d, max_d, -len, edge.entityID]
      end
    end

    def resolve_queue_edge(model, item)
      e = nil
      pid = item[:pid]
      if pid && model.respond_to?(:find_entity_by_persistent_id)
        begin
          found = model.find_entity_by_persistent_id(pid)
          e = found if found.is_a?(Sketchup::Edge) && found.valid?
        rescue StandardError
          e = nil
        end
      end
      if e.nil?
        fallback = item[:edge]
        e = fallback if fallback.is_a?(Sketchup::Edge) && fallback.valid?
      end
      e
    end

    def queue_item_for_edge(edge)
      pid = edge.persistent_id if edge.respond_to?(:persistent_id)
      { pid: pid, edge: edge }
    end

    def remove_queue_item!(queue, pid_done, edge)
      queue.reject! do |item|
        (pid_done && item[:pid] == pid_done) || item[:edge].equal?(edge)
      end
    end

    def remove_queue_edges!(queue, edges)
      edges.each do |te|
        pid_te = te.respond_to?(:persistent_id) ? te.persistent_id : nil
        remove_queue_item!(queue, pid_te, te)
      end
    end

    # CAD-style: three equal-radius fillets on a box corner share a spherical vertex blend
    # (see e.g. solid-modeling fillet corners). three independent caps at one point fail.
    def find_triple_orthogonal_cluster(edges)
      return nil if edges.length < 3

      by_vertex = Hash.new { |h, k| h[k] = [] }
      edges.each do |e|
        next unless e.valid?

        e.vertices.each { |v| by_vertex[v.entityID] << e if v.valid? }
      end

      by_vertex.each_value do |es|
        next if es.length != 3
        next unless es.all?(&:valid?)

        v_common = es[0].vertices.find do |vv|
          es.all? { |ed| ed.start == vv || ed.end == vv }
        end
        next unless v_common&.valid?

        us = es.map { |ed| edge_unit_from_vertex(ed, v_common) }.compact
        next if us.length != 3
        next unless pairwise_mostly_orthogonal?(us[0], us[1], us[2])

        ents0 = resolve_entities_owner(es[0])
        next unless es.all? { |ed| resolve_entities_owner(ed) == ents0 }

        return [v_common, es.sort_by(&:entityID)]
      end
      nil
    end

    def edge_unit_from_vertex(edge, vertex)
      other = edge.other_vertex(vertex)
      return nil unless other&.valid?

      d = other.position - vertex.position
      return nil if d.length < MIN_OFFSET

      d.normalize!
      d
    rescue StandardError
      nil
    end

    def pairwise_mostly_orthogonal?(u1, u2, u3)
      u1.dot(u2).abs <= ORTHOGONAL_EDGE_DOT_MAX &&
        u2.dot(u3).abs <= ORTHOGONAL_EDGE_DOT_MAX &&
        u3.dot(u1).abs <= ORTHOGONAL_EDGE_DOT_MAX
    end

    # @return [false] if nothing applied (precheck only); applied radius otherwise.
    # Raises after geometry has started on failure.
    def apply_triple_orthogonal_corner(vertex, edges)
      return false unless vertex&.valid?
      return false unless edges.length == 3

      vpos = vertex.position.clone
      us = edges.map { |e| edge_unit_from_vertex(e, vertex) }.compact
      return false unless us.length == 3

      u1, u2, u3 = us
      ents = resolve_entities_owner(edges[0])

      old_off = @offset
      r_list = []
      edges.each do |e|
        p = build_plan(e)
        return false unless p.is_a?(Hash)

        r_list << p[:offset]
      end
      r = r_list.min
      return false unless r && r > MIN_OFFSET

      plans = []
      begin
        @offset = r
        edges.sort_by(&:entityID).each do |e|
          p = build_plan(e)
          raise 'RoundCorner: triple rebuild plan failed' unless p.is_a?(Hash)

          plans << p
        end
      ensure
        @offset = old_off
      end

      skip_pts = [vpos]
      plans.each do |plan|
        plan[:arc_A] = compute_arc_points(plan, plan[:posA])
        plan[:arc_B] = compute_arc_points(plan, plan[:posB])
        raise 'RoundCorner: triple corner step failed' unless process_edge_plan(plan, skip_cap_points: skip_pts)
      end

      if @mode == :bevel
        add_triple_bevel_cap(ents, vpos, u1, u2, u3, r)
      else
        add_spherical_octant_patch(ents, vpos, u1, u2, u3, r)
      end
      r
    end

    def octant_corners_on_planes(v, u1, u2, u3, r)
      pa = Geom::Point3d.new(
        v.x + (r * (u2.x + u3.x)),
        v.y + (r * (u2.y + u3.y)),
        v.z + (r * (u2.z + u3.z))
      )
      pb = Geom::Point3d.new(
        v.x + (r * (u1.x + u3.x)),
        v.y + (r * (u1.y + u3.y)),
        v.z + (r * (u1.z + u3.z))
      )
      pc = Geom::Point3d.new(
        v.x + (r * (u1.x + u2.x)),
        v.y + (r * (u1.y + u2.y)),
        v.z + (r * (u1.z + u2.z))
      )
      [pa, pb, pc]
    end

    def sphere_center_for_orthogonal_octant(v, u1, u2, u3, r)
      Geom::Point3d.new(
        v.x + (r * (u1.x + u2.x + u3.x)),
        v.y + (r * (u1.y + u2.y + u3.y)),
        v.z + (r * (u1.z + u2.z + u3.z))
      )
    end

    def project_point_to_sphere(center, radius, p)
      d = p - center
      len = d.length
      return p if len < 1.0e-10

      s = radius / len
      Geom::Point3d.new(center.x + (d.x * s), center.y + (d.y * s), center.z + (d.z * s))
    end

    def add_triple_bevel_cap(ents, v, u1, u2, u3, r) # rubocop:disable Metrics/ParameterLists -- geometric anchor args
      pa, pb, pc = octant_corners_on_planes(v, u1, u2, u3, r)
      ents.add_face([pa, pb, pc])
    rescue StandardError
      nil
    end

    def add_spherical_octant_patch(ents, v, u1, u2, u3, r) # rubocop:disable Metrics/ParameterLists
      cen = sphere_center_for_orthogonal_octant(v, u1, u2, u3, r)
      pa, pb, pc = octant_corners_on_planes(v, u1, u2, u3, r)
      ngrid = @segments.clamp(3, 10)
      rows = spherical_triangle_grid_rows(pa, pb, pc, cen, r, ngrid)
      mesh_rows_with_triangles(ents, rows)
    rescue StandardError => e
      Yoo_Tools.log_debug("[RoundCornerTool] octant patch: #{e.class}: #{e.message}")
      nil
    end

    def spherical_triangle_grid_rows(pa, pb, pc, center, radius, n) # rubocop:disable Metrics/ParameterLists
      rows = []
      (0..n).each do |i|
        row = []
        (0..(n - i)).each do |j|
          k = n - i - j
          wa = i / n.to_f
          wb = j / n.to_f
          wc = k / n.to_f
          q = Geom::Point3d.new(
            (pa.x * wa) + (pb.x * wb) + (pc.x * wc),
            (pa.y * wa) + (pb.y * wb) + (pc.y * wc),
            (pa.z * wa) + (pb.z * wb) + (pc.z * wc)
          )
          row << project_point_to_sphere(center, radius, q)
        end
        rows << row
      end
      rows
    end

    def mesh_rows_with_triangles(ents, rows)
      created = []
      (0...(rows.length - 1)).each do |ri|
        r0 = rows[ri]
        r1 = rows[ri + 1]
        r1.length.times do |j|
          f = ents.add_face([r0[j], r0[j + 1], r1[j]])
          created << f if f&.valid?
          next unless r1[j + 1]

          f2 = ents.add_face([r0[j + 1], r1[j + 1], r1[j]])
          created << f2 if f2&.valid?
        end
      end
      created
    end

    # ----- Apply -----

    def apply!(view)
      model = view.model
      gather_and_compute

      if @plans.empty?
        UI.beep
        Sketchup.status_text = 'Round Corner: select edges first.'
        return
      end

      pending = dedupe_edges(model.selection.grep(Sketchup::Edge).select(&:valid?))
      created_count = 0
      failed_count = 0
      queue = pending.map { |e| queue_item_for_edge(e) }

      model.start_operation('Round Corner', true)
      begin
        max_safety = [queue.length * 4, 256].max
        safety = 0
        while queue.any? && safety < max_safety
          safety += 1

          dropped = 0
          queue.reject! do |item|
            e = resolve_queue_edge(model, item)
            item[:edge] = e
            if e&.valid?
              false
            else
              dropped += 1
              true
            end
          end
          failed_count += dropped if dropped.positive?
          break if queue.empty?

          pending_edges = queue.filter_map { |item| item[:edge] if item[:edge]&.valid? }.uniq

          triple = find_triple_orthogonal_cluster(pending_edges)
          if triple
            vertex, t_edges = triple
            if apply_triple_orthogonal_corner(vertex, t_edges)
              created_count += 3
              remove_queue_edges!(queue, t_edges)
              next
            end
            # else: prechecks failed — fall through to single-edge handling
          end

          pairs = edge_plan_pairs(pending_edges)
          if pairs.empty?
            failed_count += queue.length
            queue.clear
            break
          end

          edge, plan = pick_next_edge_plan(pairs, pending_edges)
          pid_done = edge.respond_to?(:persistent_id) ? edge.persistent_id : nil
          plan[:arc_A] = compute_arc_points(plan, plan[:posA])
          plan[:arc_B] = compute_arc_points(plan, plan[:posB])

          ok = process_edge_plan(plan)
          if ok
            created_count += 1
          else
            failed_count += 1
          end
          remove_queue_item!(queue, pid_done, edge)
        end
        failed_count += queue.length if queue.any? && safety >= max_safety
        model.commit_operation
      rescue StandardError => e
        model.abort_operation
        Yoo_Tools.log_debug("[RoundCornerTool] #{e.class}: #{e.message}\n#{e.backtrace&.join("\n")}")
        UI.messagebox("Round Corner failed.\n\n#{e.class}: #{e.message}")
        return
      end

      model.selection.clear
      gather_and_compute
      msg = format(
        'Round Corner: %<ok>d edge(s) processed, %<fail>d failed.',
        ok: created_count, fail: failed_count
      )
      Sketchup.status_text = msg
      view.invalidate
    end

    # Build all geometry for one edge plan. Returns true on success.
    def process_edge_plan(plan, skip_cap_points: nil)
      edge = plan[:edge]
      return false unless edge&.valid?

      f1 = plan[:f1]
      f2 = plan[:f2]
      ents = plan[:ents]
      return false unless f1&.valid? && f2&.valid? && ents

      vA = plan[:vA]
      vB = plan[:vB]
      arc_A = plan[:arc_A]
      arc_B = plan[:arc_B]
      return false if arc_A.length < 2 || arc_B.length < 2

      pA0 = arc_A.first
      pAn = arc_A.last
      pB0 = arc_B.first
      pBn = arc_B.last

      strip_f1 = ents.add_face(vA.position, pA0, pB0, vB.position)
      return false unless strip_f1&.valid?

      strip_f2 = ents.add_face(vA.position, pAn, pBn, vB.position)
      unless strip_f2&.valid?
        strip_f1.erase! if strip_f1.valid?
        return false
      end

      strip_f1.erase! if strip_f1.valid?
      strip_f2.erase! if strip_f2.valid?

      edge.erase! if edge.valid?

      add_arc_strip_faces(plan, ents)
      add_corner_cap(vA.position, arc_A, ents, skip_cap_points: skip_cap_points)
      add_corner_cap(vB.position, arc_B, ents, skip_cap_points: skip_cap_points)

      true
    rescue StandardError => e
      Yoo_Tools.log_debug("[RoundCornerTool] edge plan failed: #{e.class}: #{e.message}")
      false
    end

    def add_arc_strip_faces(plan, ents)
      arc_A = plan[:arc_A]
      arc_B = plan[:arc_B]
      n = arc_A.length - 1
      created = []
      (0...n).each do |i|
        quad = [arc_A[i], arc_A[i + 1], arc_B[i + 1], arc_B[i]]
        f = ents.add_face(quad)
        created << f if f&.valid?
      end
      smooth_arc_strip(created) if @soft_smooth && @mode == :round
      created
    end

    def smooth_arc_strip(faces)
      return if faces.length < 2

      faces.each_cons(2) do |a, b|
        next unless a&.valid? && b&.valid?

        shared = a.edges & b.edges
        shared.each do |e|
          next unless e.valid?

          e.soft = true
          e.smooth = true
          e.casts_shadows = false
        end
      end
    end

    def add_corner_cap(vertex_pos, arc_pts, ents, skip_cap_points: nil)
      return nil if skip_corner_cap?(vertex_pos, skip_cap_points)

      polygon = [vertex_pos] + arc_pts
      polygon = dedupe_polygon(polygon)
      return nil if polygon.length < 3

      f = ents.add_face(polygon)
      return nil unless f&.valid?

      if @mode == :round && arc_pts.length >= 3
        f.edges.each do |fe|
          next unless fe.valid?

          sp = fe.start.position
          ep = fe.end.position
          # Soften only the curved boundary (edges between arc points, not the radii from apex).
          next if points_equal?(sp, vertex_pos) || points_equal?(ep, vertex_pos)

          fe.soft = true
          fe.smooth = true
          fe.casts_shadows = false
        end
      end
      f
    rescue StandardError
      nil
    end

    def skip_corner_cap?(vertex_pos, skip_cap_points)
      return false unless skip_cap_points

      skip_cap_points.any? { |sp| vertex_pos.distance(sp) < SKIP_CAP_POINT_DISTANCE }
    end

    def dedupe_polygon(points)
      out = []
      points.each do |p|
        out << p if out.empty? || !points_equal?(out.last, p)
      end
      out.pop if out.length >= 2 && points_equal?(out.first, out.last)
      out
    end

    def points_equal?(a, b)
      (a.x - b.x).abs < POSITION_TOL &&
        (a.y - b.y).abs < POSITION_TOL &&
        (a.z - b.z).abs < POSITION_TOL
    end

    # ----- Drawing -----

    def draw_edges(view)
      @plans.each do |plan|
        e = plan[:edge]
        next unless e&.valid?

        color = if plan[:vA_shared] || plan[:vB_shared]
                  Sketchup::Color.new(45, 167, 207)
                elsif plan[:unsafe]
                  Sketchup::Color.new(255, 60, 60)
                elsif plan[:capped]
                  Sketchup::Color.new(255, 180, 0)
                else
                  Sketchup::Color.new(60, 200, 80)
                end
        view.line_width = 4
        view.drawing_color = color
        view.draw(GL_LINES, e.start.position, e.end.position)
      end
      view.line_width = 1
    end

    def draw_overlay(view)
      lines = overlay_lines
      return if lines.empty?

      ui = ui_scale
      pos = [@mouse_x + (OVERLAY_OFFSET_X * ui), @mouse_y + (OVERLAY_OFFSET_Y * ui)]
      ops = { color: Sketchup::Color.new(255, 255, 255), size: (FONT_SIZE * ui).round }
      metrics = overlay_bounds_px(view, pos, lines, ui)
      pad_x = (OVERLAY_PADDING_X * ui).round
      pad_y = (OVERLAY_PADDING_Y * ui).round

      bg_left = metrics[:left] - pad_x
      bg_top = metrics[:top] - pad_y
      bg_right = metrics[:right] + pad_x
      bg_bottom = metrics[:bottom] + pad_y

      box_height = bg_bottom - bg_top
      lift = box_height + (8 * ui).round
      bg_top -= lift
      bg_bottom -= lift
      pos[1] -= lift

      bg = Sketchup::Color.new(0, 0, 0, 150)
      bd = Sketchup::Color.new(255, 255, 255, 90)
      view.drawing_color = bg
      pts2d = [[bg_left, bg_top], [bg_right, bg_top], [bg_right, bg_bottom], [bg_left, bg_bottom]]
      begin
        view.draw2d(GL_QUADS, pts2d)
      rescue StandardError
        view.draw2d(GL_TRIANGLE_FAN, pts2d)
      end
      view.line_width = 1
      view.drawing_color = bd
      view.draw2d(GL_LINE_LOOP, pts2d)

      line_height = ((FONT_SIZE + 4) * ui).round
      lines.each_with_index do |line, i|
        p = [pos[0], pos[1] + (i * line_height)]
        view.draw_text(p, line, ops)
      end
    end

    def overlay_lines
      base = [
        format('Round Corner — %<m>s', m: MODE_LABELS[@mode]),
        format('Offset: %<o>s   Segments: %<s>d', o: format_length(@offset), s: @segments),
        format('Tab = round/bevel   Ctrl+Tab = smooth %<sm>s   F6 cap %<c>s',
               sm: @soft_smooth ? 'ON' : 'OFF',
               c: @auto_cap ? 'ON' : 'OFF')
      ]
      if @plans.empty?
        base << 'Select edges between two faces, then activate.'
      else
        capped = @plans.count { |p| p[:capped] }
        unsafe = @plans.count { |p| p[:unsafe] }
        shared = @plans.count { |p| p[:vA_shared] || p[:vB_shared] }
        base << format('Edges: %<n>d   capped: %<c>d   unsafe: %<u>d   junction: %<j>d',
                       n: @plans.length, c: capped, u: unsafe, j: shared)
        base << 'Click or Enter to apply.'
      end
      base
    end

    def update_status
      if @plans.empty?
        Sketchup.status_text = 'Round Corner: select edges, then activate. (Tab mode; Ctrl+Tab smooth; F6 cap)'
      else
        capped = @plans.count { |p| p[:capped] }
        unsafe = @plans.count { |p| p[:unsafe] }
        shared = @plans.count { |p| p[:vA_shared] || p[:vB_shared] }
        msg = format(
          'Round Corner: %<m>s | offset %<o>s | seg %<s>d | %<n>d edge(s)',
          m: MODE_LABELS[@mode],
          o: format_length(@offset),
          s: @segments,
          n: @plans.length
        )
        msg += format(' | %<c>d capped', c: capped) if capped.positive?
        msg += format(' | %<u>d UNSAFE', u: unsafe) if unsafe.positive?
        msg += format(' | %<j>d junction', j: shared) if shared.positive?
        msg += " | cap #{@auto_cap ? 'ON' : 'OFF'} | click or Enter"
        Sketchup.status_text = msg
      end
      Sketchup.vcb_label = 'Offset / Ns'
      Sketchup.vcb_value = format_length(@offset)
    rescue StandardError
      nil
    end

    def parse_length(text)
      cleaned = text.to_s.strip
      return nil if cleaned.empty?

      cleaned.to_l.to_f
    rescue ArgumentError, TypeError
      nil
    end

    def format_length(len)
      Sketchup.format_length(len)
    rescue StandardError
      len.to_s
    end

    def ui_scale
      UI.respond_to?(:scale_factor) ? UI.scale_factor.to_f : 1.0
    end

    def overlay_bounds_px(view, pos, lines, ui)
      line_height = ((FONT_SIZE + 4) * ui).round
      max_width = lines.map { |line| text_width_px(view, line) }.max || 0
      {
        left: pos[0],
        top: pos[1],
        right: pos[0] + max_width,
        bottom: pos[1] + (line_height * lines.length)
      }
    end

    def text_width_px(view, text)
      if view.respond_to?(:text_width)
        view.text_width(text)
      else
        (text.length * FONT_SIZE * 0.6).ceil
      end
    end
  end
  # rubocop:enable Metrics/ClassLength, Metrics/MethodLength, Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity, Naming/MethodName, Naming/MethodParameterName, Naming/VariableName, SketchupSuggestions/Compatibility
end
