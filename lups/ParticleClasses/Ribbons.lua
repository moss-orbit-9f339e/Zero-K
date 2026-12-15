-- $Id: Ribbons.lua 3171 2008-11-06 09:06:29Z det $
-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

local Ribbon = {}
Ribbon.__index = Ribbon

local RibbonShader
local widthLoc, quadsLoc
local oldPosUniform = {}
local lastTexture

local DLists = {}

-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

function Ribbon.GetInfo()
	return {
		name      = "Ribbon",
		backup    = "", --// backup class, if this class doesn't work (old cards,ati's,etc.)
		desc      = "",

		layer     = 1, --// extreme simply z-ordering :x

		--// gfx requirement
		fbo       = false,
		shader    = true,
		rtt       = false,
		ctt       = false,
	}
end

Ribbon.Default = {
	layer = 1,

	life     = math.huge,
	unit     = nil,
	projectile=nil,
	piece    = 0,
	width    = 1,
	size     = 24, --//max 256
	color    = {0.9,0.9,1,1},
	texture  = "bitmaps/GPL/Lups/jet.bmp",
	decayRate = 0.01,

	worldspace = true,
	repeatEffect = true,
	dieGameFrame = math.huge,
	
	isvalid = true,
}

-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

local spGetUnitDefID         = Spring.GetUnitDefID
local spGetUnitIsDead        = Spring.GetUnitIsDead
local spIsUnitValid          = Spring.IsUnitValid
local spIsSphereInView       = Spring.IsSphereInView
local spGetUnitVelocity      = Spring.GetUnitVelocity
local spGetUnitPiecePosition = Spring.GetUnitPiecePosition
local spGetUnitViewPosition  = Spring.GetUnitViewPosition
local spGetUnitPiecePosDir   = Spring.GetUnitPiecePosDir
local spGetUnitVectors       = Spring.GetUnitVectors
local spGetProjectilePosition = Spring.GetProjectilePosition
local spGetProjectileVelocity = Spring.GetProjectileVelocity
local glUniform    = gl.Uniform
local glUniformInt = gl.UniformInt
local glUseShader  = gl.UseShader
local glColor      = gl.Color
local glCallList   = gl.CallList
local glTexture    = gl.Texture
local glBlending   = gl.Blending
local GL_ONE = GL.ONE
local GL_SRC_ALPHA = GL.SRC_ALPHA
local GL_ONE_MINUS_SRC_ALPHA = GL.ONE_MINUS_SRC_ALPHA

local function GetPiecePos(unit,piece)
	local x,y,z = spGetUnitViewPosition(unit,false)
	local front,up,right = spGetUnitVectors(unit)
	local px,py,pz = spGetUnitPiecePosition(unit,piece)
	return x + (pz*front[1] + py*up[1] + px*right[1]),
				 y + (pz*front[2] + py*up[2] + px*right[2]),
				 z + (pz*front[3] + py*up[3] + px*right[3])
end

-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

-- Both renderers replace the newest ring sample with the live tip.
local function Tip(fx, interpolate)
	if interpolate and fx.isvalid then
		if fx.unit then
			local x, y, z = spGetUnitPiecePosDir(fx.unit, fx.piecenum)
			local ux, uy, uz = spGetUnitViewPosition(fx.unit, true)
			local _, _, _, mx, my, mz = Spring.GetUnitPosition(fx.unit, true)
			if z and uz and mz then
				return x + (ux - mx), y + (uy - my), z + (uz - mz)
			end
			if z then return x, y, z end
		elseif fx.projectile then
			local x, y, z = spGetProjectilePosition(fx.projectile)
			if z then return x, y, z end
		end
	end
	local p = fx.oldPos[fx.posIdx]
	return p[1], p[2], p[3]
end

local batchShader, firstLoc, vao, buffer
local capacity = 0
local ribbons, data = {}, {}
local batching
local uploadedFrame, uploadedCount
local uploadedIDs = {}

local function DeleteBatch()
	if buffer then buffer:Delete() end
	if vao then vao:Delete() end
	if batchShader then gl.DeleteShader(batchShader) end
	buffer, vao, batchShader, capacity = nil, nil, nil, 0
	uploadedFrame, uploadedCount, batching = nil, nil, false
end

local function CreateBatch()
	if GetLupsSetting("ribbonbatch", 1) == 0 or not (Platform.glHaveGL4 and gl.GetVBO and gl.GetVAO) then
		return
	end
	batchShader = gl.CreateShader({
		vertex = [[
			#version 430 compatibility
			layout(std430, binding = 4) readonly buffer Ribbons { float data[]; };
			uniform int first;
			out vec2 uv;
			out vec4 color;

			vec3 viewPoint(int i) {
				return (gl_ModelViewMatrix * vec4(data[i], data[i+1], data[i+2], 1.0)).xyz;
			}

			void main() {
				int row = 4 * (first + gl_InstanceID);
				int start = int(data[row+3]);
				int quads = int(data[start+4]);
				float width = data[start+5];
				// The same two triangles and UVs as the display list.
				const int corner[6] = int[6](0, 1, 2, 0, 2, 3);
				int c = corner[gl_VertexID % 6];
				int point = gl_VertexID / 6 + (c < 2 ? 1 : 0);
				float side = (c == 0 || c == 3) ? -1.0 : 1.0;
				int pos = start + 6 + point * 3;
				vec3 v = viewPoint(point == quads ? row : pos);
				vec3 up = point == quads ? v - viewPoint(pos - 3)
				                          : viewPoint(point + 1 == quads ? row : pos + 3) - v;
				v += normalize(cross(up, v)) * side * width;
				gl_Position = gl_ProjectionMatrix * vec4(v, 1.0);
				uv = vec2((side + 1.0) * 0.5, float(point) / float(quads));
				color = vec4(data[start], data[start+1], data[start+2], data[start+3]);
			}
		]],
		fragment = [[
			#version 430 compatibility
			uniform sampler2D ribbonTex;
			in vec2 uv;
			in vec4 color;
			void main() {
				gl_FragColor = texture2D(ribbonTex, uv) * color;
			}
		]],
		uniformInt = {ribbonTex = 0},
	})
	if not batchShader then return end
	firstLoc = gl.GetUniformLocation(batchShader, "first")
	vao = gl.GetVAO()
	if not vao then DeleteBatch() end
end

-- The buffer starts with one vec4 per visible ribbon: tip xyz and the
-- offset of its color, dimensions and history. Only the tips interpolate.
local function PackHistory(n)
	for i = 1, #ribbons do
		local fx = ribbons[i]
		uploadedIDs[i] = fx.id
		data[4*i] = n
		local color = fx.color
		local alpha = color[4] or 1
		if fx.blendfactor < 1 then alpha = alpha * fx.blendfactor end
		data[n+1], data[n+2], data[n+3], data[n+4] = color[1], color[2], color[3], alpha
		data[n+5], data[n+6] = fx.quads0, fx.width
		n = n + 6
		local history, size, j = fx.oldPos, fx.size, fx.posIdx
		for _ = 1, fx.quads0 do
			j = (j == size) and 1 or j + 1
			local p = history[j]
			data[n+1], data[n+2], data[n+3] = p[1], p[2], p[3]
			n = n + 3
		end
	end
	return n
end

local function UploadBatch()
	-- LUPS updates histories and fade once per sim frame. Visibility and
	-- order can change between draws, so check every row before reuse.
	local refresh = uploadedFrame ~= thisGameFrame or uploadedCount ~= #ribbons
	local interpolate = Spring.GetFrameTimeOffset() > 0
	local n = 0
	for i = 1, #ribbons do
		local fx = ribbons[i]
		if uploadedIDs[i] ~= fx.id then refresh = true end
		data[n+1], data[n+2], data[n+3] = Tip(fx, interpolate)
		n = n + 4
	end
	if refresh then
		n = PackHistory(n)
		uploadedFrame, uploadedCount = thisGameFrame, #ribbons
	end

	-- Recoil allocates SSBOs in vec4s. Only pad the end of the whole pass.
	while n % 4 ~= 0 do
		n = n + 1
		data[n] = 0
	end
	-- Offsets in the buffer must be exact single-precision integers.
	if n > 16777216 then return false end
	if n > capacity then
		if buffer then buffer:Delete() end
		buffer = gl.GetVBO(GL.SHADER_STORAGE_BUFFER, true)
		if not buffer then return false end
		capacity = math.max(n, capacity * 2)
		buffer:Define(capacity / 4, 1)
	end
	if buffer:Upload(data, nil, 0, 1, n) ~= n * 4 then return false end
	buffer:BindBufferRange(4)
	return true
end

local function DrawBatch()
	local ok, uploaded = pcall(UploadBatch)
	if not ok or not uploaded then
		DeleteBatch()
		for i = 1, #ribbons do Ribbon.Draw(ribbons[i]) end
		return
	end

	glUseShader(batchShader)
	-- Only combine adjacent ribbons. Keep the texture and blend order.
	local first = 1
	while first <= #ribbons do
		local fx = ribbons[first]
		local last = first
		while last < #ribbons and ribbons[last+1].texture == fx.texture and ribbons[last+1].size == fx.size do
			last = last + 1
		end
		glTexture(0, ":c:" .. fx.texture)
		glUniformInt(firstLoc, first - 1)
		vao:DrawArrays(GL.TRIANGLES, 6 * fx.quads0, 0, last - first + 1)
		first = last + 1
	end
	buffer:UnbindBufferRange(4)
end

function Ribbon:BeginDraw()
	if batchShader then
		local _, _, paused = Spring.GetGameSpeed()
		batching = not paused
	end
	glUseShader(RibbonShader)
	glBlending(GL_SRC_ALPHA,GL_ONE)
end


function Ribbon:EndDraw()
	if #ribbons > 0 then
		DrawBatch()
		for i = 1, #ribbons do ribbons[i] = nil end
	end
	glUseShader(0)
	glBlending(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA)
	glTexture(0,false)
	lastTexture = nil
	glColor(1,1,1,1)
end


function Ribbon:Draw()
	
	if batching and self.worldspace then
		ribbons[#ribbons + 1] = self
		return
	end

	local quads0 = self.quads0
	if self.texture ~= lastTexture then
	glTexture(0,":c:"..self.texture)
	lastTexture = self.texture
	end
	glUniform(widthLoc, self.width )
	glUniformInt(quadsLoc, quads0 )
	
	-- Paused drawing involves a bunch of nonsense because Update() happens, causing the latest position
	-- to be put in the table. However, it looks like units in paused games are drawn in the position
	-- they were in at the start of the previous frame. So the latest position in the table has to be
	-- discarded.
	local _, _, paused = Spring.GetGameSpeed()

	--// insert old pos
	local j = ((self.posIdx==self.size) and 1) or (self.posIdx+1)
	for i = 1,quads0 - (paused and 1 or 0) do
		local dir = self.oldPos[j]
		j = ((j==self.size) and 1) or (j+1)
		glUniform( oldPosUniform[i] , dir[1], dir[2], dir[3] )
	end
	
	if paused then
		local dir = self.oldPos[j]
		local prev = self.oldPos[(j == 1 and self.size) or j - 1]
		glUniform( oldPosUniform[quads0] , (prev[1] + dir[1])/2, (prev[2] + dir[2])/2, (prev[3] + dir[3])/2 )
		glUniform( oldPosUniform[quads0 + 1] , dir[1], dir[2], dir[3] )
	else
		glUniform(oldPosUniform[quads0+1], Tip(self, Spring.GetFrameTimeOffset() > 0))
	end


	--// define color and add speed blending (don't show ribbon for slow/landing units!)
	if (self.blendfactor<1) then
		local clr = self.color
		glColor(clr[1],clr[2],clr[3],clr[4]*self.blendfactor)
	else
		glColor(self.color)
	end
	glCallList(DLists[quads0])
end

-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

function Ribbon.Initialize()
	RibbonShader = gl.CreateShader({
		vertex = [[
			uniform float width;
			uniform int   quads;
			uniform vec3  oldPos[256];

			varying vec2 texCoord;

			void main()
			{
				 vec3 updir,right;
				 vec3 vertex = oldPos[int(gl_MultiTexCoord0.w)];
				 gl_Position = gl_ModelViewMatrix * vec4(vertex,1.0);

				 vec3 vertex2,pos2;
				 if (int(gl_MultiTexCoord0.w) == quads) {
					 vertex2 = oldPos[int(gl_MultiTexCoord0.w)-1];
					 pos2   = (gl_ModelViewMatrix * vec4(vertex2,1.0)).xyz;
					 updir = gl_Position.xyz - pos2.xyz;
				 }else{
					 vertex2 = oldPos[int(gl_MultiTexCoord0.w)+1];
					 pos2   = (gl_ModelViewMatrix * vec4(vertex2,1.0)).xyz;
					 updir = pos2.xyz - gl_Position.xyz;
				 }

				 right = normalize( cross(updir,gl_Position.xyz) );

				 gl_Position.xyz += right * gl_MultiTexCoord0.x * width;
				 gl_Position    = gl_ProjectionMatrix * gl_Position;

				 texCoord      = gl_MultiTexCoord0.pt;
				 gl_FrontColor = gl_Color;
			}
		]],
		fragment = [[
			uniform sampler2D ribbonTex;

			varying vec2 texCoord;

			void main()
			{
				 gl_FragColor = texture2D(ribbonTex, texCoord )*gl_Color;
			}
		]],
		uniformInt={
			ribbonTex = 0,
		},
	})

	if (RibbonShader == nil) then
		print(PRIO_MAJOR,"LUPS->Ribbon: critical shader error: "..gl.GetShaderLog())
		return false
	end

	if not pcall(CreateBatch) then DeleteBatch() end

	widthLoc = gl.GetUniformLocation(RibbonShader, 'width')
	quadsLoc = gl.GetUniformLocation(RibbonShader, 'quads')

	for i=1,256 do
		oldPosUniform[i] = gl.GetUniformLocation(RibbonShader,"oldPos["..(i-1).."]")
	end
end


function Ribbon.Finalize()
	DeleteBatch()
	if (gl.DeleteShader) then
		gl.DeleteShader(RibbonShader)
	end

	while (next(DLists)) do
		local i,v = next(DLists)
		DLists[i] = nil
		gl.DeleteList(v)
	end
end

-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

function Ribbon:Update(n)
	self.isvalid = (self.unit and spGetUnitIsDead(self.unit) == false) or (self.projectile and Spring.GetProjectileDefID(self.projectile))
	if (self.isvalid) then
		local x,y,z
		if self.unit then
			x, y, z = spGetUnitPiecePosDir(self.unit, self.piecenum)
		elseif self.projectile then
			x, y, z = spGetProjectilePosition(self.projectile)
		end
		if x and y and z then
			self.posIdx = (self.posIdx % self.size)+1
			self.oldPos[self.posIdx] = {x, y, z}

			local vx, vy, vz
			if self.unit then
				vx, vy, vz = spGetUnitVelocity(self.unit)
			elseif self.projectile then
				vx, vy, vz = spGetProjectileVelocity(self.projectile)
			end
			if vx and vy and vz then
				self.blendfactor = (vx*vx+vy*vy+vz*vz)/30
			end
		end
	else
		local lastIndex = self.posIdx
		self.posIdx = (self.posIdx % self.size)+1
		self.oldPos[self.posIdx] = self.oldPos[lastIndex]
		
		self.blendfactor = self.blendfactor - n * self.decayRate
	end
end


function Ribbon:Visible()
	self.isvalid = (self.unit and spGetUnitIsDead(self.unit) == false) or (self.projectile and Spring.GetProjectileDefID(self.projectile))
		
	if self.noIconDraw then
		if not Spring.IsUnitVisible(self.unit, radius, self.noIconDraw) then
			return false
		end
	end
	local pos = self.oldPos[self.posIdx]
	return (self.blendfactor>0) and (spIsSphereInView(pos[1],pos[2],pos[3], self.radius))
end


function Ribbon:Valid()
	return self.isvalid or (self.blendfactor>0)
end

-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

local function CreateDList(quads0)
	for i=0,quads0-1 do
		local tex_t      = i/quads0
		local tex_t_next = (i+1)/quads0

		gl.TexCoord(-1,tex_t_next,0,i+1)
		gl.Vertex(0,0,0)
		gl.TexCoord(1,tex_t_next,1,i+1)
		gl.Vertex(0,0,0)
		gl.TexCoord(1,tex_t,1,i)
		gl.Vertex(0,0,0)
		gl.TexCoord(-1,tex_t,0,i)
		gl.Vertex(0,0,0)
	end
end


-- used if repeatEffect=true;
function Ribbon:ReInitialize()
	self.dieGameFrame = self.dieGameFrame + self.life
end


function Ribbon:CreateParticle()
	if (self.size>256) then self.size=256
	elseif (self.size<2) then self.size=2 end

	self.posIdx = 1
	self.quads0 = self.size-1
	self.blendfactor = 1

	local x,y,z
	if self.unit then
		x,y,z = spGetUnitPiecePosDir(self.unit,self.piecenum)
	elseif self.projectile then
		x,y,z = spGetProjectilePosition(self.projectile)
	end
	local curpos = {x,y,z}

	self.oldPos = {}
	for i=1,self.size do
		self.oldPos[i] = curpos
	end

	local udid  = self.unit and spGetUnitDefID(self.unit)
	local weapon = self.weapon
	local speed = self.speed or (UnitDefs[udid] and UnitDefs[udid].speed) or (weapon and WeaponDefs[weapon] and WeaponDefs[weapon].projectilespeed*30) or 100
	self.radius = (speed/30.0)*self.size

	if (not DLists[self.quads0]) then
		DLists[self.quads0] = gl.CreateList(gl.BeginEnd,GL.QUADS,CreateDList,self.quads0)
	end

	self.startGameFrame = thisGameFrame
	self.dieGameFrame   = self.startGameFrame + self.life
end

-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

local MergeTable   = MergeTable
local setmetatable = setmetatable

function Ribbon.Create(Options)
	local newObject = MergeTable(Options, Ribbon.Default)
	setmetatable(newObject,Ribbon)  -- make handle lookup
	newObject:CreateParticle()
	return newObject
end

function Ribbon:Destroy()
end

-----------------------------------------------------------------------------------------------------------------
-----------------------------------------------------------------------------------------------------------------

return Ribbon
