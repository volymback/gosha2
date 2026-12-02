#!/bin/bash
set -e
cat > build.gradle <<'GOSHA_EOF'
plugins {
	id 'net.fabricmc.fabric-loom' version "${loom_version}"
	id 'maven-publish'
}

base {
	archivesName = "gosha"
}

loom {
	splitEnvironmentSourceSets()

	mods {
		"gosha" {
			sourceSet sourceSets.main
			sourceSet sourceSets.client
		}
	}
}

dependencies {
	minecraft "com.mojang:minecraft:${project.minecraft_version}"
	implementation "net.fabricmc:fabric-loader:${project.loader_version}"
	implementation "net.fabricmc.fabric-api:fabric-api:${project.fabric_api_version}"
}

processResources {
	def version = project.version
	inputs.property "version", version

	filesMatching("fabric.mod.json") {
		expand "version": version
	}
}

tasks.withType(JavaCompile).configureEach {
	it.options.release = 25
}

java {
	withSourcesJar()
	sourceCompatibility = JavaVersion.VERSION_25
	targetCompatibility = JavaVersion.VERSION_25
}
GOSHA_EOF
cat > gradle.properties <<'GOSHA_EOF'
org.gradle.jvmargs=-Xmx2G
org.gradle.parallel=true
org.gradle.configuration-cache=false

# Fabric (Minecraft 26.1.2)
minecraft_version=26.1.2
loader_version=0.19.3
loom_version=1.17-SNAPSHOT
fabric_api_version=0.155.2+26.1.2

# Mod
version=1.0.0
group=com.gosha
GOSHA_EOF
cat > settings.gradle <<'GOSHA_EOF'
pluginManagement {
	repositories {
		maven {
			name = 'Fabric'
			url = 'https://maven.fabricmc.net/'
		}
		mavenCentral()
		gradlePluginPortal()
	}
}

rootProject.name = 'gosha'
GOSHA_EOF
mkdir -p src/client/java/com/gosha/client
cat > src/client/java/com/gosha/client/GoshaClient.java <<'GOSHA_EOF'
package com.gosha.client;

import com.gosha.entity.ModEntities;
import net.fabricmc.api.ClientModInitializer;
import net.minecraft.client.renderer.entity.EntityRenderers;

public class GoshaClient implements ClientModInitializer {
	@Override
	public void onInitializeClient() {
		EntityRenderers.register(ModEntities.GOSHA, GoshaRenderer::new);
	}
}
GOSHA_EOF
mkdir -p src/client/java/com/gosha/client
cat > src/client/java/com/gosha/client/GoshaRenderer.java <<'GOSHA_EOF'
package com.gosha.client;

import com.gosha.GoshaMod;
import com.gosha.entity.GoshaEntity;
import net.minecraft.client.model.HumanoidModel;
import net.minecraft.client.model.geom.ModelLayers;
import net.minecraft.client.renderer.entity.EntityRendererProvider;
import net.minecraft.client.renderer.entity.HumanoidMobRenderer;
import net.minecraft.client.renderer.entity.state.HumanoidRenderState;
import net.minecraft.resources.Identifier;

/** Модель человека (как у игрока) со скином Гоши. */
public class GoshaRenderer extends HumanoidMobRenderer<GoshaEntity, HumanoidRenderState, HumanoidModel<HumanoidRenderState>> {
	private static final Identifier TEXTURE =
			Identifier.fromNamespaceAndPath(GoshaMod.MOD_ID, "textures/entity/gosha.png");

	public GoshaRenderer(EntityRendererProvider.Context context) {
		super(context, new HumanoidModel<>(context.bakeLayer(ModelLayers.PLAYER)), 0.5f);
	}

	@Override
	public HumanoidRenderState createRenderState() {
		return new HumanoidRenderState();
	}

	@Override
	public Identifier getTextureLocation(HumanoidRenderState state) {
		return TEXTURE;
	}
}
GOSHA_EOF
mkdir -p src/main/java/com/gosha
cat > src/main/java/com/gosha/GoshaMod.java <<'GOSHA_EOF'
package com.gosha;

import com.gosha.entity.GoshaSpawner;
import com.gosha.entity.ModEntities;
import net.fabricmc.api.ModInitializer;
import net.fabricmc.fabric.api.command.v2.CommandRegistrationCallback;
import net.fabricmc.fabric.api.networking.v1.ServerPlayConnectionEvents;
import net.minecraft.commands.Commands;
import net.minecraft.network.chat.Component;
import net.minecraft.server.level.ServerPlayer;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public class GoshaMod implements ModInitializer {
	public static final String MOD_ID = "gosha";
	public static final Logger LOGGER = LoggerFactory.getLogger(MOD_ID);

	private static final String MET_TAG = "gosha_met";

	@Override
	public void onInitialize() {
		ModEntities.registerModEntityTypes();
		ModEntities.registerAttributes();

		// Первый вход в мир: Гоша появляется и здоровается.
		ServerPlayConnectionEvents.JOIN.register((handler, sender, server) -> {
			ServerPlayer player = handler.getPlayer();
			if (!player.getTags().contains(MET_TAG)) {
				player.addTag(MET_TAG);
				GoshaSpawner.spawnFor(player, true);
			}
		});

		// /gosha: позвать Гошу (если потерялся) или создать нового.
		CommandRegistrationCallback.EVENT.register((dispatcher, registryAccess, environment) ->
				dispatcher.register(Commands.literal("gosha").executes(ctx -> {
					ServerPlayer player = ctx.getSource().getPlayerOrException();
					boolean existed = GoshaSpawner.callOrSpawn(player);
					ctx.getSource().sendSuccess(
							() -> Component.literal(existed ? "Гоша идёт к тебе!" : "Гоша появился!"),
							false
					);
					return 1;
				}))
		);

		LOGGER.info("Gosha loaded");
	}
}
GOSHA_EOF
mkdir -p src/main/java/com/gosha/entity
cat > src/main/java/com/gosha/entity/GoshaEntity.java <<'GOSHA_EOF'
package com.gosha.entity;

import com.gosha.entity.goal.FollowOwnerGoal;
import java.util.UUID;
import net.minecraft.sounds.SoundEvent;
import net.minecraft.sounds.SoundEvents;
import net.minecraft.world.damagesource.DamageSource;
import net.minecraft.world.entity.EntityType;
import net.minecraft.world.entity.PathfinderMob;
import net.minecraft.world.entity.ai.attributes.AttributeSupplier;
import net.minecraft.world.entity.ai.attributes.Attributes;
import net.minecraft.world.entity.ai.goal.FloatGoal;
import net.minecraft.world.entity.ai.goal.LookAtPlayerGoal;
import net.minecraft.world.entity.ai.goal.RandomLookAroundGoal;
import net.minecraft.world.entity.ai.goal.WaterAvoidingRandomStrollGoal;
import net.minecraft.world.entity.player.Player;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.storage.ValueInput;
import net.minecraft.world.level.storage.ValueOutput;

/**
 * Гоша: друг с человеческим телом. Ходит за хозяином, бегает, прыгает,
 * мяукает (звуки кота).
 */
public class GoshaEntity extends PathfinderMob {
	private UUID ownerUuid;
	private int hopCooldown = 100;

	public GoshaEntity(EntityType<? extends GoshaEntity> type, Level level) {
		super(type, level);
		this.setPersistenceRequired();
	}

	public static AttributeSupplier.Builder createGoshaAttributes() {
		return PathfinderMob.createMobAttributes()
				.add(Attributes.MAX_HEALTH, 20)
				.add(Attributes.MOVEMENT_SPEED, 0.3)
				.add(Attributes.FOLLOW_RANGE, 32);
	}

	@Override
	protected void registerGoals() {
		this.goalSelector.addGoal(0, new FloatGoal(this));
		this.goalSelector.addGoal(1, new FollowOwnerGoal(this, 1.2, 5.0f, 2.5f));
		this.goalSelector.addGoal(2, new WaterAvoidingRandomStrollGoal(this, 0.8));
		this.goalSelector.addGoal(3, new LookAtPlayerGoal(this, Player.class, 8.0f));
		this.goalSelector.addGoal(4, new RandomLookAroundGoal(this));
	}

	// ---- хозяин ----

	public void setOwner(Player player) {
		this.ownerUuid = player.getUUID();
	}

	public UUID getOwnerUuid() {
		return this.ownerUuid;
	}

	public Player getOwner() {
		if (this.ownerUuid == null) {
			return null;
		}
		return this.level().getPlayerByUUID(this.ownerUuid);
	}

	// ---- прыжки "для души" ----

	@Override
	public void tick() {
		super.tick();
		if (!this.level().isClientSide()) {
			if (this.hopCooldown > 0) {
				this.hopCooldown--;
			} else if (this.onGround() && this.getNavigation().isDone() && this.random.nextInt(200) == 0) {
				this.getJumpControl().jump();
				this.hopCooldown = 100;
			}
		}
	}

	// ---- звуки кота ----

	@Override
	protected SoundEvent getAmbientSound() {
		return SoundEvents.CAT_AMBIENT;
	}

	@Override
	protected SoundEvent getHurtSound(DamageSource source) {
		return SoundEvents.CAT_HURT;
	}

	@Override
	protected SoundEvent getDeathSound() {
		return SoundEvents.CAT_DEATH;
	}

	// ---- сохранение ----

	@Override
	protected void addAdditionalSaveData(ValueOutput output) {
		super.addAdditionalSaveData(output);
		if (this.ownerUuid != null) {
			output.putString("Owner", this.ownerUuid.toString());
		}
	}

	@Override
	protected void readAdditionalSaveData(ValueInput input) {
		super.readAdditionalSaveData(input);
		input.getString("Owner").ifPresent(s -> {
			try {
				this.ownerUuid = UUID.fromString(s);
			} catch (IllegalArgumentException ignored) {
				// битое значение, игнорируем
			}
		});
	}
}
GOSHA_EOF
mkdir -p src/main/java/com/gosha/entity
cat > src/main/java/com/gosha/entity/GoshaSpawner.java <<'GOSHA_EOF'
package com.gosha.entity;

import java.util.List;
import net.minecraft.network.chat.Component;
import net.minecraft.server.level.ServerLevel;
import net.minecraft.server.level.ServerPlayer;
import net.minecraft.sounds.SoundEvents;
import net.minecraft.world.entity.EntitySpawnReason;

public final class GoshaSpawner {
	private GoshaSpawner() {
	}

	/** Создаёт Гошу рядом с игроком. */
	public static void spawnFor(ServerPlayer player, boolean greet) {
		ServerLevel level = (ServerLevel) player.level();
		GoshaEntity gosha = ModEntities.GOSHA.create(level, EntitySpawnReason.COMMAND);
		if (gosha == null) {
			return;
		}
		gosha.setPos(player.getX(), player.getY(), player.getZ());
		gosha.setOwner(player);
		level.addFreshEntity(gosha);

		if (greet) {
			gosha.playSound(SoundEvents.CAT_PURREOW, 1.0f, 1.0f);
			player.sendSystemMessage(Component.literal("<Гоша> Мяу! Привет! Я Гоша. Теперь я буду ходить рядом с тобой."));
		}
	}

	/** Если Гоша уже есть, зовёт его к игроку; иначе создаёт нового. Возвращает true, если Гоша уже был. */
	public static boolean callOrSpawn(ServerPlayer player) {
		ServerLevel level = (ServerLevel) player.level();
		List<? extends GoshaEntity> mine = level.getEntities(
				ModEntities.GOSHA,
				g -> player.getUUID().equals(g.getOwnerUuid())
		);
		if (!mine.isEmpty()) {
			GoshaEntity gosha = mine.get(0);
			gosha.setPos(player.getX(), player.getY(), player.getZ());
			gosha.getNavigation().stop();
			gosha.playSound(SoundEvents.CAT_AMBIENT, 1.0f, 1.0f);
			return true;
		}
		spawnFor(player, false);
		return false;
	}
}
GOSHA_EOF
mkdir -p src/main/java/com/gosha/entity
cat > src/main/java/com/gosha/entity/ModEntities.java <<'GOSHA_EOF'
package com.gosha.entity;

import com.gosha.GoshaMod;
import net.fabricmc.fabric.api.object.builder.v1.entity.FabricDefaultAttributeRegistry;
import net.minecraft.core.Registry;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.core.registries.Registries;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.EntityType;
import net.minecraft.world.entity.MobCategory;

public class ModEntities {
	public static final EntityType<GoshaEntity> GOSHA = register(
			"gosha",
			EntityType.Builder.<GoshaEntity>of(GoshaEntity::new, MobCategory.CREATURE)
					.sized(0.6f, 1.8f)
	);

	private static <T extends Entity> EntityType<T> register(String name, EntityType.Builder<T> builder) {
		ResourceKey<EntityType<?>> key = ResourceKey.create(
				Registries.ENTITY_TYPE,
				Identifier.fromNamespaceAndPath(GoshaMod.MOD_ID, name)
		);
		return Registry.register(BuiltInRegistries.ENTITY_TYPE, key, builder.build(key));
	}

	public static void registerModEntityTypes() {
		GoshaMod.LOGGER.info("Registering entities for " + GoshaMod.MOD_ID);
	}

	public static void registerAttributes() {
		FabricDefaultAttributeRegistry.register(GOSHA, GoshaEntity.createGoshaAttributes());
	}
}
GOSHA_EOF
mkdir -p src/main/java/com/gosha/entity/goal
cat > src/main/java/com/gosha/entity/goal/FollowOwnerGoal.java <<'GOSHA_EOF'
package com.gosha.entity.goal;

import com.gosha.entity.GoshaEntity;
import java.util.EnumSet;
import net.minecraft.world.entity.ai.goal.Goal;
import net.minecraft.world.entity.player.Player;

/** Гоша идёт за хозяином; если сильно отстал, переносится к нему. */
public class FollowOwnerGoal extends Goal {
	private final GoshaEntity gosha;
	private final double speed;
	private final float startDistance;
	private final float stopDistance;
	private Player target;
	private int recalcDelay;

	public FollowOwnerGoal(GoshaEntity gosha, double speed, float startDistance, float stopDistance) {
		this.gosha = gosha;
		this.speed = speed;
		this.startDistance = startDistance;
		this.stopDistance = stopDistance;
		this.setFlags(EnumSet.of(Goal.Flag.MOVE, Goal.Flag.LOOK));
	}

	@Override
	public boolean canUse() {
		Player owner = this.gosha.getOwner();
		if (owner == null || owner.isSpectator()) {
			return false;
		}
		if (this.gosha.distanceToSqr(owner) < (double) (this.startDistance * this.startDistance)) {
			return false;
		}
		this.target = owner;
		return true;
	}

	@Override
	public boolean canContinueToUse() {
		return this.target != null
				&& this.target.isAlive()
				&& this.gosha.distanceToSqr(this.target) > (double) (this.stopDistance * this.stopDistance);
	}

	@Override
	public void start() {
		this.recalcDelay = 0;
	}

	@Override
	public void stop() {
		this.target = null;
		this.gosha.getNavigation().stop();
	}

	@Override
	public void tick() {
		this.gosha.getLookControl().setLookAt(this.target, 10.0f, (float) this.gosha.getMaxHeadXRot());
		if (--this.recalcDelay <= 0) {
			this.recalcDelay = 10;
			if (this.gosha.distanceToSqr(this.target) > 30.0 * 30.0) {
				// слишком далеко (например, хозяин телепортировался): догоняем
				this.gosha.setPos(this.target.getX(), this.target.getY(), this.target.getZ());
				this.gosha.getNavigation().stop();
			} else {
				this.gosha.getNavigation().moveTo(this.target, this.speed);
			}
		}
	}
}
GOSHA_EOF
mkdir -p src/main/resources/assets/gosha/lang
cat > src/main/resources/assets/gosha/lang/en_us.json <<'GOSHA_EOF'
{
	"entity.gosha.gosha": "Gosha"
}
GOSHA_EOF
mkdir -p src/main/resources/assets/gosha/lang
cat > src/main/resources/assets/gosha/lang/ru_ru.json <<'GOSHA_EOF'
{
	"entity.gosha.gosha": "Гоша"
}
GOSHA_EOF
mkdir -p src/main/resources
cat > src/main/resources/fabric.mod.json <<'GOSHA_EOF'
{
	"schemaVersion": 1,
	"id": "gosha",
	"version": "${version}",
	"name": "Гоша",
	"description": "Гоша: друг-компаньон, который ходит рядом с тобой.",
	"authors": ["you"],
	"license": "All-Rights-Reserved",
	"environment": "*",
	"entrypoints": {
		"main": ["com.gosha.GoshaMod"],
		"client": ["com.gosha.client.GoshaClient"]
	},
	"depends": {
		"fabricloader": ">=0.18.0",
		"minecraft": "~26.1",
		"java": ">=25",
		"fabric-api": "*"
	}
}
GOSHA_EOF
